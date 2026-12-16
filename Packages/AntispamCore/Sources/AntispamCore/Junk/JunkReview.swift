import Foundation

public struct JunkMessage: Sendable, Equatable {
    public let id: Int
    public let messageID: String

    public init(id: Int, messageID: String) {
        self.id = id
        self.messageID = messageID
    }
}

public protocol JunkMailbox: Sendable {
    func messages() async throws -> [JunkMessage]
    func source(of message: JunkMessage) async throws -> Data
    func moveToInbox(_ message: JunkMessage) async throws
}

/// Looks for good mail that a server or Mail's own filter put into Junk.
public struct JunkReview: Sendable {
    public struct Summary: Sendable, Equatable {
        public var records: [DecisionRecord] = []
        public var newlyRejected: [String] = []
        public var failures: [String] = []
    }

    private let mailbox: any JunkMailbox
    private let policy: SpamPolicy
    private let log: DecisionLog
    private let newMailLog: DecisionLog
    private let judged: StoredStrings
    private let rejectedSenders: StoredStrings
    private let classify: @Sendable (ParsedMessage) async throws -> Classification

    public init(
        mailbox: any JunkMailbox, policy: SpamPolicy, log: DecisionLog, newMailLog: DecisionLog,
        judged: StoredStrings, rejectedSenders: StoredStrings,
        classify: @escaping @Sendable (ParsedMessage) async throws -> Classification
    ) {
        self.mailbox = mailbox
        self.policy = policy
        self.log = log
        self.newMailLog = newMailLog
        self.judged = judged
        self.rejectedSenders = rejectedSenders
        self.classify = classify
    }

    /// Judges every message once. A moved message that is in Junk again was put back by the user:
    /// it stays there, and so does all later mail from its sender.
    /// With `moving` off, good mail is only logged as a suggestion, and moved by the first run that has it on.
    public func run(moving: Bool) async throws -> Summary {
        // The extension sees mail that arrives in Inbox: if it is in Junk now, the user or the extension put it there.
        try await judged.add(newMailLog.records().compactMap(\.messageID))
        let judgedIDs = Set(try await judged.values())
        let history = await newestRecords()
        // Without a Message-ID there is no telling whether the message was already judged.
        let messages = try await mailbox.messages().filter { !$0.messageID.isEmpty }

        var summary = Summary()
        let putBack = messages.compactMap { history[$0.messageID] }.filter { $0.action == .moveToInbox }
        summary.newlyRejected = try await rejectedSenders.add(putBack.compactMap(\.senderAddress))
        let rejected = Set(try await rejectedSenders.values())

        for message in messages {
            do {
                if let record = history[message.messageID] {
                    if moving, let moved = try await moveSuggestion(record, of: message, rejected: rejected) {
                        summary.records.append(moved)
                    }
                } else if !judgedIDs.contains(message.messageID),
                          let record = try await judge(message, moving: moving, rejected: rejected) {
                    summary.records.append(record)
                }
            } catch {
                summary.failures.append(String(describing: error))
            }
        }
        return summary
    }

    /// Returns nil for mail from a rejected sender, which is not worth a request to Jev.
    private func judge(_ message: JunkMessage, moving: Bool, rejected: Set<String>) async throws -> DecisionRecord? {
        let parsed = MIMEParser.parse(try await mailbox.source(of: message))
        let from = parsed.values(of: "From").first ?? ""
        if let sender = DecisionRecord.senderAddress(in: from), rejected.contains(sender) {
            try await judged.add([message.messageID])
            return nil
        }
        let classification = try await classify(parsed)
        let isGood = policy.isGood(classification)
        if isGood && moving { try await mailbox.moveToInbox(message) }
        let record = DecisionRecord(
            from: from,
            subject: parsed.values(of: "Subject").first ?? "",
            messageID: message.messageID,
            outcome: .classified(classification, isGood ? (moving ? .moveToInbox : .suggestInbox) : .none)
        )
        try await judged.add([message.messageID])
        try await log.append(record)
        return record
    }

    private func moveSuggestion(
        _ suggestion: DecisionRecord, of message: JunkMessage, rejected: Set<String>
    ) async throws -> DecisionRecord? {
        guard case let .classified(classification, .suggestInbox) = suggestion.outcome,
              // The threshold may have been raised after the suggestion.
              policy.isGood(classification),
              !(suggestion.senderAddress.map(rejected.contains) ?? false)
        else { return nil }
        try await mailbox.moveToInbox(message)
        let record = DecisionRecord(
            from: suggestion.from, subject: suggestion.subject, messageID: suggestion.messageID,
            outcome: .classified(classification, .moveToInbox)
        )
        try await log.append(record)
        return record
    }

    private func newestRecords() async -> [String: DecisionRecord] {
        Dictionary(
            await log.records().compactMap { record in record.messageID.map { ($0, record) } },
            uniquingKeysWith: { newest, _ in newest }
        )
    }
}

extension DecisionRecord {
    var action: SpamAction? {
        if case let .classified(_, action) = outcome { action } else { nil }
    }

    var senderAddress: String? { Self.senderAddress(in: from) }

    /// The address in a From header, lowercased: `"Shop" <News@shop.example>` and `news@shop.example` are one sender.
    static func senderAddress(in from: String) -> String? {
        let address = from.lastIndex(of: "<").map { from[from.index(after: $0)...].prefix { $0 != ">" } } ?? from[...]
        let trimmed = address.trimmingCharacters(in: .whitespaces).lowercased()
        return trimmed.isEmpty ? nil : trimmed
    }
}
