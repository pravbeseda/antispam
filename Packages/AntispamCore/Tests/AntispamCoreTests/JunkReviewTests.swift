import Foundation
import Testing
@testable import AntispamCore

private actor FakeJunk: JunkMailbox {
    private(set) var junk: [JunkMessage]
    private(set) var moved: [Int] = []
    private(set) var read: [Int] = []
    private let unreadable: Set<Int>

    init(_ messageIDs: [String], unreadable: Set<Int> = []) {
        junk = messageIDs.enumerated().map { JunkMessage(id: $0.offset, messageID: $0.element) }
        self.unreadable = unreadable
    }

    func messages() -> [JunkMessage] { junk }

    func source(of message: JunkMessage) throws -> Data {
        read.append(message.id)
        if unreadable.contains(message.id) { throw JevError.invalidResponse }
        // "name@shop" comes from that sender, anything else from the default one.
        let sender = message.messageID.split(separator: "@").dropFirst().first.map { "News <Info@\($0).example>" } ?? "a@example.com"
        return Data("From: \(sender)\nSubject: \(message.messageID)\n\nHi\n".utf8)
    }

    func moveToInbox(_ message: JunkMessage) {
        moved.append(message.id)
        junk.removeAll { $0 == message }
    }

    func putBack(_ message: JunkMessage) { junk.append(message) }

    func receive(_ messages: [JunkMessage]) { junk.append(contentsOf: messages) }
}

@Suite struct JunkReviewTests {
    private let directory = FileManager.default.temporaryDirectory.appending(path: "junk-review-\(UUID())")
    private let log: DecisionLog
    private let newMailLog: DecisionLog
    private let judged: StoredStrings
    private let rejectedSenders: StoredStrings

    init() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        log = DecisionLog(fileURL: directory.appending(path: "junk.json"))
        newMailLog = DecisionLog(fileURL: directory.appending(path: "new.json"))
        judged = StoredStrings(fileURL: directory.appending(path: "judged.json"))
        rejectedSenders = StoredStrings(fileURL: directory.appending(path: "senders.json"))
    }

    private func review(
        _ mailbox: FakeJunk, _ category: SpamCategory = .legit, _ confidence: Double = 0.95, threshold: Double = 0.9
    ) -> JunkReview {
        JunkReview(
            mailbox: mailbox, policy: SpamPolicy(threshold: threshold), log: log, newMailLog: newMailLog,
            judged: judged, rejectedSenders: rejectedSenders
        ) { _ in
            Classification(category: category, confidence: confidence)
        }
    }

    @Test func movesConfidentLegitMail() async throws {
        let mailbox = FakeJunk(["one"])
        let summary = try await review(mailbox).run(moving: true)

        #expect(await mailbox.moved == [0])
        let record = try #require(summary.records.first)
        #expect(summary.failures.isEmpty)
        #expect(await log.records().map(\.id) == [record.id])
        #expect(record.messageID == "one")
        #expect(record.subject == "one")
        #expect(record.outcome == .classified(Classification(category: .legit, confidence: 0.95), .moveToInbox))
    }

    @Test(arguments: [(SpamCategory.legit, 0.89), (.promo, 0.99), (.spam, 0.5), (.phishing, 0.5)])
    func leavesEverythingElseInJunk(category: SpamCategory, confidence: Double) async throws {
        let mailbox = FakeJunk(["one"])
        _ = try await review(mailbox, category, confidence).run(moving: true)

        #expect(await mailbox.moved.isEmpty)
        #expect(await log.records().map(\.outcome) == [.classified(Classification(category: category, confidence: confidence), .none)])
    }

    @Test func onlySuggestsUntilMovingIsOnThenMovesWithoutJudgingAgain() async throws {
        let mailbox = FakeJunk(["one"])
        _ = try await review(mailbox).run(moving: false)
        #expect(await mailbox.moved.isEmpty)
        #expect(await log.records().map(\.outcome) == [.classified(Classification(category: .legit, confidence: 0.95), .suggestInbox)])

        _ = try await review(mailbox, .spam).run(moving: true)
        #expect(await mailbox.moved == [0])
        #expect(await mailbox.read == [0])
    }

    @Test func aSuggestionBelowARaisedThresholdStays() async throws {
        let mailbox = FakeJunk(["one"])
        _ = try await review(mailbox).run(moving: false)
        _ = try await review(mailbox, threshold: 0.97).run(moving: true)

        #expect(await mailbox.moved.isEmpty)
    }

    @Test func doesNotMoveAgainWhatTheUserPutBack() async throws {
        let mailbox = FakeJunk(["one"])
        _ = try await review(mailbox).run(moving: false)
        _ = try await review(mailbox).run(moving: true)
        await mailbox.putBack(JunkMessage(id: 7, messageID: "one"))
        _ = try await review(mailbox).run(moving: true)

        #expect(await mailbox.moved == [0])
    }

    @Test func puttingAMessageBackKeepsItsSenderInJunk() async throws {
        let mailbox = FakeJunk(["one@shop"])
        _ = try await review(mailbox).run(moving: true)
        await mailbox.putBack(JunkMessage(id: 1, messageID: "one@shop"))
        await mailbox.receive([JunkMessage(id: 2, messageID: "two@shop"), JunkMessage(id: 3, messageID: "one@bank")])
        let summary = try await review(mailbox).run(moving: true)

        #expect(await mailbox.moved == [0, 3])
        #expect(summary.newlyRejected == ["info@shop.example"])
        #expect(try await review(mailbox).run(moving: true).newlyRejected.isEmpty)
    }

    @Test func aPendingSuggestionFromARejectedSenderStays() async throws {
        let mailbox = FakeJunk(["one@shop"])
        _ = try await review(mailbox).run(moving: true)
        await mailbox.receive([JunkMessage(id: 2, messageID: "two@shop")])
        _ = try await review(mailbox).run(moving: false)
        await mailbox.putBack(JunkMessage(id: 1, messageID: "one@shop"))
        _ = try await review(mailbox).run(moving: true)

        #expect(await mailbox.moved == [0])
    }

    @Test(arguments: [
        ("\"TikTok\" <Notify@TikTok.example>", "notify@tiktok.example"),
        ("\"a <b@c>\" <d@e>", "d@e"),
        (" plain@example.com ", "plain@example.com"),
        ("", nil),
    ] as [(String, String?)])
    func senderAddress(from: String, expected: String?) {
        #expect(DecisionRecord(from: from, subject: "", outcome: .failed(reason: "")).senderAddress == expected)
    }

    @Test func skipsMailSeenOnArrivalEvenAfterItLeavesThatLog() async throws {
        try await newMailLog.append(DecisionRecord(from: "a", subject: "s", messageID: "one", outcome: .failed(reason: "test")))
        try await newMailLog.append(DecisionRecord(
            from: "a", subject: "s", messageID: "two", outcome: .classified(Classification(category: .legit, confidence: 1), .none)
        ))
        let mailbox = FakeJunk(["one", "two"])
        _ = try await review(mailbox).run(moving: true)
        #expect(await mailbox.read.isEmpty)

        try FileManager.default.removeItem(at: directory.appending(path: "new.json"))
        _ = try await review(mailbox).run(moving: true)
        #expect(await mailbox.read.isEmpty)
    }

    @Test func aFailedMessageIsReportedAndRetried() async throws {
        let mailbox = FakeJunk(["one", "two"], unreadable: [0])
        for _ in 1...2 {
            let summary = try await review(mailbox, .spam).run(moving: true)
            #expect(summary.failures.count == 1)
        }
        #expect(await mailbox.read == [0, 1, 0])
    }

    @Test func ignoresMailWithoutMessageID() async throws {
        let mailbox = FakeJunk([""])
        _ = try await review(mailbox).run(moving: true)
        #expect(await mailbox.read.isEmpty)
    }

    @Test func storedStringsKeepTheNewest() async throws {
        let url = directory.appending(path: "limited.json")
        try await StoredStrings(fileURL: url, limit: 2).add(["one", "two", "three", "three"])
        #expect(try await StoredStrings(fileURL: url).values() == ["two", "three"])
    }
}
