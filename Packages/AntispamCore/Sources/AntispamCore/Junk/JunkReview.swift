import Foundation

public struct JunkMessage: Sendable, Equatable {
    public let id: Int
    public let account: String
    public let messageID: String
    public let sender: String

    public init(id: Int, account: String, messageID: String, sender: String) {
        self.id = id
        self.account = account
        self.messageID = messageID
        self.sender = sender
    }

    /// Mail's own ID changes when a message moves, and a message sent to two accounts has one Message-ID.
    var key: String { "\(account) \(messageID)" }
}

public protocol JunkMailbox: Sendable {
    func messages() async throws -> [JunkMessage]
    func source(of message: JunkMessage) async throws -> Data
    func moveToInbox(_ message: JunkMessage) async throws
}

/// Looks for good mail that a server or Mail's own filter put into Junk.
public struct JunkReview: Sendable {
    public struct Summary: Sendable {
        public var records: [DecisionRecord] = []
        public var failures: [String] = []
    }

    private let mailbox: any JunkMailbox
    private let policy: SpamPolicy
    private let ledger: JunkLedger
    private let seenOnArrival: StoredStrings
    private let classify: @Sendable (ParsedMessage) async throws -> Classification

    public init(
        mailbox: any JunkMailbox, policy: SpamPolicy, ledger: JunkLedger, seenOnArrival: StoredStrings,
        classify: @escaping @Sendable (ParsedMessage) async throws -> Classification
    ) {
        self.mailbox = mailbox
        self.policy = policy
        self.ledger = ledger
        self.seenOnArrival = seenOnArrival
        self.classify = classify
    }

    /// Judges every message once. With `moving` off, good mail is only recorded as a suggestion,
    /// and moved by the first run that has it on.
    public func run(moving: Bool) async throws -> Summary {
        // Without a Message-ID there is no telling whether the message was already judged.
        let messages = try await mailbox.messages().filter { !$0.messageID.isEmpty }
        var summary = Summary()
        summary.records = try await rejectPutBack(messages)

        let known = try await ledger.records()
        let rejectedSenders = Set(known.values.filter { $0.action == .keepInJunk }.compactMap(\.senderAddress))
        // The extension sees mail that arrives in Inbox: if it is in Junk now, the user or the extension put it there.
        let seen = try await seenOnArrival.values()
        var moved: [(message: JunkMessage, record: DecisionRecord)] = []

        for message in messages {
            if let sender = DecisionRecord.senderAddress(in: message.sender), rejectedSenders.contains(sender) { continue }
            let decided = known[message.key]
            if decided == nil, seen.contains(message.messageID) { continue }
            do {
                var record = if let decided { decided } else { try await judge(message) }
                if moving, shouldMove(record) {
                    try await mailbox.moveToInbox(message)
                    record = try await ledger.save(record.changed(to: .moveToInbox), for: message)
                    moved.append((message, record))
                }
                if record != decided { summary.records.append(record) }
            } catch {
                summary.failures.append(String(describing: error))
            }
        }
        summary.failures += try await undoUnfinished(moved)
        return summary
    }

    /// A moved message that is in Junk again was put back by the user: it stays there, and so does all mail from its sender.
    private func rejectPutBack(_ messages: [JunkMessage]) async throws -> [DecisionRecord] {
        let known = try await ledger.records()
        var rejected: [DecisionRecord] = []
        for message in messages {
            guard let record = known[message.key], record.action == .moveToInbox else { continue }
            rejected.append(try await ledger.save(record.changed(to: .keepInJunk), for: message))
        }
        return rejected
    }

    /// A move that Mail accepted but did not carry out must not look like a message the user put back.
    private func undoUnfinished(_ moved: [(message: JunkMessage, record: DecisionRecord)]) async throws -> [String] {
        guard !moved.isEmpty else { return [] }
        let inJunk = Set(try await mailbox.messages().map(\.key))
        var failures: [String] = []
        for (message, record) in moved where inJunk.contains(message.key) {
            try await ledger.save(record.changed(to: .suggestInbox), for: message)
            failures.append("Mail did not move a message to the Inbox")
        }
        return failures
    }

    private func judge(_ message: JunkMessage) async throws -> DecisionRecord {
        let parsed = MIMEParser.parse(try await mailbox.source(of: message))
        let classification = try await classify(parsed)
        return try await ledger.save(DecisionRecord(
            from: message.sender,
            subject: parsed.values(of: "Subject").first ?? "",
            outcome: .classified(classification, policy.isGood(classification) ? .suggestInbox : .none)
        ), for: message)
    }

    private func shouldMove(_ record: DecisionRecord) -> Bool {
        guard case let .classified(classification, .suggestInbox) = record.outcome else { return false }
        // The threshold may have been raised after the suggestion.
        return policy.isGood(classification)
    }
}

extension DecisionRecord {
    var action: SpamAction? {
        if case let .classified(_, action) = outcome { action } else { nil }
    }

    var senderAddress: String? { Self.senderAddress(in: from) }

    /// The address in a sender, lowercased: `"Shop" <News@shop.example>` and `news@shop.example` are one sender.
    static func senderAddress(in sender: String) -> String? {
        let address = sender.lastIndex(of: "<").map { sender[sender.index(after: $0)...].prefix { $0 != ">" } } ?? sender[...]
        let trimmed = address.trimmingCharacters(in: .whitespaces).lowercased()
        return trimmed.isEmpty ? nil : trimmed
    }

    func changed(to action: SpamAction) -> DecisionRecord {
        guard case let .classified(classification, _) = outcome else { return self }
        return DecisionRecord(from: from, subject: subject, outcome: .classified(classification, action))
    }
}
