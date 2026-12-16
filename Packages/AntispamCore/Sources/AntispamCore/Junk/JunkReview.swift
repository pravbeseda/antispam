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
    struct Key: Hashable, CustomStringConvertible {
        let account: String
        let messageID: String

        var description: String { "\(account) \(messageID)" }
    }

    var key: Key { Key(account: account, messageID: messageID) }
}

extension JunkMessage.Key {
    /// Mail's account IDs have no spaces.
    init?(_ description: String) {
        guard let space = description.firstIndex(of: " ") else { return nil }
        self.init(account: String(description[..<space]), messageID: String(description[description.index(after: space)...]))
    }
}

public protocol JunkMailbox: Sendable {
    func messages() async throws -> [JunkMessage]
    func source(of message: JunkMessage) async throws -> Data
    func moveToInbox(_ message: JunkMessage) async throws
    /// Returns once Mail has had time to compare its mailboxes with the servers.
    func sync() async throws
    func inboxMessageIDs(account: String) async throws -> Set<String>
    /// Returns false if the account's archive does not hold the message.
    func moveFromArchiveToInbox(account: String, messageID: String) async throws -> Bool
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
        var movedNow: Set<JunkMessage.Key> = []

        for message in messages {
            if let sender = DecisionRecord.senderAddress(in: message.sender), rejectedSenders.contains(sender) { continue }
            let decided = known[message.key.description]
            if decided == nil, seen.contains(message.messageID) { continue }
            do {
                let record = if let decided { decided } else { try await judge(message) }
                if moving, shouldMove(record) {
                    try await mailbox.moveToInbox(message)
                    summary.records.append(try await ledger.save(record.changed(to: .movingToInbox), for: message.key))
                    movedNow.insert(message.key)
                } else if record != decided {
                    summary.records.append(record)
                }
            } catch {
                summary.failures.append(String(describing: error))
            }
        }
        do {
            let finished = try await confirmMoves(movedNow: movedNow)
            summary.records += finished.records
            summary.failures += finished.failures
        } catch {
            summary.failures.append(String(describing: error))
        }
        return summary
    }

    /// A moved message that is in Junk again was put back by the user: it stays there, and so does all mail from its sender.
    private func rejectPutBack(_ messages: [JunkMessage]) async throws -> [DecisionRecord] {
        let known = try await ledger.records()
        var rejected: [DecisionRecord] = []
        for message in messages {
            guard let record = known[message.key.description], [.movingToInbox, .moveToInbox].contains(record.action) else { continue }
            rejected.append(try await ledger.save(record.changed(to: .keepInJunk), for: message.key))
        }
        return rejected
    }

    /// Makes sure that moved messages stay in the Inbox.
    ///
    /// Mail takes a message out of Gmail's Junk by copying it to the archive and labelling the copy as Inbox.
    /// Gmail accepts the label but ignores it, so at the next sync the message is in neither Junk nor the Inbox.
    /// By then Mail knows the copy, and moving it from the archive works.
    ///
    /// Mail does not tell when it has synced, so a move that looks fine right away is confirmed only by the next run.
    private func confirmMoves(
        movedNow: Set<JunkMessage.Key>
    ) async throws -> (records: [DecisionRecord], failures: [String]) {
        var moves = try await ledger.unconfirmedMoves()
        guard !moves.isEmpty else { return ([], []) }
        var confirmed: [DecisionRecord] = []
        var failures: [String] = []

        try await mailbox.sync()
        let inJunk = Set(try await mailbox.messages().map(\.key))
        var inInbox = try await inboxKeys(of: moves.map(\.key))
        var repaired: Set<JunkMessage.Key> = []
        for (key, record) in moves {
            if inJunk.contains(key) {
                // It came back within this run: the server refused the move, which says nothing about its sender.
                try await ledger.save(record.changed(to: .suggestInbox), for: key)
                failures.append("The message did not leave Junk: \(record.subject)")
            } else if !inInbox.contains(key),
                      try await mailbox.moveFromArchiveToInbox(account: key.account, messageID: key.messageID) {
                repaired.insert(key)
            } else if !movedNow.contains(key) {
                // In the Inbox, or in none of the three because the user has already dealt with it.
                confirmed.append(try await ledger.save(record.changed(to: .moveToInbox), for: key))
            }
        }

        guard !repaired.isEmpty else { return (confirmed, failures) }
        try await mailbox.sync()
        moves.removeAll { !repaired.contains($0.key) }
        inInbox = try await inboxKeys(of: moves.map(\.key))
        for (key, record) in moves {
            if inInbox.contains(key) {
                confirmed.append(try await ledger.save(record.changed(to: .moveToInbox), for: key))
            } else {
                failures.append("The message did not reach the Inbox: \(record.subject)")
            }
        }
        return (confirmed, failures)
    }

    private func inboxKeys(of keys: [JunkMessage.Key]) async throws -> Set<JunkMessage.Key> {
        var found: Set<JunkMessage.Key> = []
        for (account, keys) in Dictionary(grouping: keys, by: \.account) {
            let messageIDs = try await mailbox.inboxMessageIDs(account: account)
            found.formUnion(keys.filter { messageIDs.contains($0.messageID) })
        }
        return found
    }

    private func judge(_ message: JunkMessage) async throws -> DecisionRecord {
        let parsed = MIMEParser.parse(try await mailbox.source(of: message))
        let classification = try await classify(parsed)
        return try await ledger.save(DecisionRecord(
            from: message.sender,
            subject: parsed.values(of: "Subject").first ?? "",
            outcome: .classified(classification, policy.isGood(classification) ? .suggestInbox : .none)
        ), for: message.key)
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
