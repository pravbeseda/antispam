import Foundation
import Testing
@testable import AntispamCore

private actor FakeJunk: JunkMailbox {
    private(set) var junk: [JunkMessage]
    private(set) var moved: [JunkMessage] = []
    private(set) var read: [JunkMessage] = []
    private var failingMoves: Int
    private let unreadable: Set<String>
    private let ignoresMoves: Bool

    init(_ junk: [JunkMessage], unreadable: Set<String> = [], failingMoves: Int = 0, ignoresMoves: Bool = false) {
        self.junk = junk
        self.unreadable = unreadable
        self.failingMoves = failingMoves
        self.ignoresMoves = ignoresMoves
    }

    func messages() -> [JunkMessage] { junk }

    func source(of message: JunkMessage) throws -> Data {
        read.append(message)
        if unreadable.contains(message.messageID) { throw JevError.invalidResponse }
        return Data("Subject: \(message.messageID)\n\nHi\n".utf8)
    }

    func moveToInbox(_ message: JunkMessage) throws {
        if failingMoves > 0 {
            failingMoves -= 1
            throw JevError.invalidResponse
        }
        moved.append(message)
        if !ignoresMoves { junk.removeAll { $0 == message } }
    }

    func receive(_ messages: JunkMessage...) { junk.append(contentsOf: messages) }
}

private func message(_ messageID: String, from sender: String = "Shop <News@shop.example>", account: String = "work") -> JunkMessage {
    JunkMessage(id: 0, account: account, messageID: messageID, sender: sender)
}

@Suite struct JunkReviewTests {
    private let ledger: JunkLedger
    private let seenOnArrival: StoredStrings
    private let ledgerURL: URL

    init() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "junk-review-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        ledgerURL = directory.appending(path: "ledger.json")
        ledger = JunkLedger(fileURL: ledgerURL)
        seenOnArrival = StoredStrings(fileURL: directory.appending(path: "seen.json"))
    }

    @discardableResult
    private func run(
        _ mailbox: FakeJunk, moving: Bool = true, threshold: Double = 0.9,
        _ category: SpamCategory = .legit, _ confidence: Double = 0.95
    ) async throws -> JunkReview.Summary {
        try await JunkReview(
            mailbox: mailbox, policy: SpamPolicy(threshold: threshold), ledger: ledger, seenOnArrival: seenOnArrival
        ) { _ in Classification(category: category, confidence: confidence) }.run(moving: moving)
    }

    private func actions() async throws -> [SpamAction?] {
        try await JunkLedger(fileURL: ledgerURL).newestFirst().map(\.action)
    }

    @Test func movesConfidentLegitMail() async throws {
        let mailbox = FakeJunk([message("one")])
        let summary = try await run(mailbox)

        #expect(await mailbox.moved.map(\.messageID) == ["one"])
        #expect(summary.failures.isEmpty)
        let record = try #require(summary.records.first)
        #expect(record.from == "Shop <News@shop.example>")
        #expect(record.subject == "one")
        #expect(record.outcome == .classified(Classification(category: .legit, confidence: 0.95), .moveToInbox))
        #expect(try await actions() == [.moveToInbox])
    }

    @Test(arguments: [(SpamCategory.legit, 0.89), (.promo, 0.99), (.spam, 0.5), (.phishing, 0.5)])
    func leavesEverythingElseInJunk(category: SpamCategory, confidence: Double) async throws {
        let mailbox = FakeJunk([message("one")])
        try await run(mailbox, category, confidence)

        #expect(await mailbox.moved.isEmpty)
        #expect(try await actions() == [SpamAction.none])
    }

    @Test func onlySuggestsUntilMovingIsOnThenMovesWithoutJudgingAgain() async throws {
        // More messages than the decisions table of the extension keeps.
        let mailbox = FakeJunk((0..<250).map { message("\($0)") })
        try await run(mailbox, moving: false)
        #expect(await mailbox.moved.isEmpty)
        #expect(try await actions() == Array(repeating: .suggestInbox, count: 250))

        try await run(mailbox, .spam)
        #expect(await mailbox.moved.count == 250)
        #expect(await mailbox.read.count == 250)
    }

    @Test func aSuggestionBelowARaisedThresholdStays() async throws {
        let mailbox = FakeJunk([message("one")])
        try await run(mailbox, moving: false)
        try await run(mailbox, threshold: 0.97)

        #expect(await mailbox.moved.isEmpty)
    }

    @Test func puttingAMessageBackKeepsItsSenderInJunk() async throws {
        let mailbox = FakeJunk([message("one")])
        try await run(mailbox)
        await mailbox.receive(message("suggested"))
        try await run(mailbox, moving: false)

        await mailbox.receive(message("one"), message("new", from: "news@SHOP.example"), message("bank", from: "bank@example.com"))
        let summary = try await run(mailbox)
        try await run(mailbox)

        #expect(await mailbox.moved.map(\.messageID) == ["one", "bank"])
        #expect(await mailbox.read.map(\.messageID) == ["one", "suggested", "bank"])
        #expect(summary.records.map(\.action) == [.keepInJunk, .moveToInbox])
    }

    @Test func aCopyInAnotherAccountIsNotAPutBackMessage() async throws {
        let mailbox = FakeJunk([message("one", account: "work")])
        try await run(mailbox)
        await mailbox.receive(message("one", account: "home"))
        try await run(mailbox)

        #expect(await mailbox.moved.map(\.account) == ["work", "home"])
    }

    @Test func aFailedMoveIsRetriedWithoutJudgingAgain() async throws {
        let mailbox = FakeJunk([message("one")], failingMoves: 1)
        #expect(try await run(mailbox).failures.count == 1)
        #expect(try await run(mailbox).failures.isEmpty)

        #expect(await mailbox.moved.count == 1)
        #expect(await mailbox.read.count == 1)
    }

    @Test func aMoveThatMailDidNotCarryOutDoesNotRejectTheSender() async throws {
        let mailbox = FakeJunk([message("one")], ignoresMoves: true)
        for _ in 1...2 {
            #expect(try await run(mailbox).failures.count == 1)
            #expect(try await actions() == [.suggestInbox])
        }
    }

    @Test func skipsMailSeenOnArrival() async throws {
        try await seenOnArrival.add("one")
        let mailbox = FakeJunk([message("one")])
        try await run(mailbox)

        #expect(await mailbox.read.isEmpty)
    }

    @Test func anUnreadableMessageIsReportedAndRetried() async throws {
        let mailbox = FakeJunk([message("one"), message("two")], unreadable: ["one"])
        for _ in 1...2 {
            #expect(try await run(mailbox, .spam).failures.count == 1)
        }
        #expect(await mailbox.read.map(\.messageID) == ["one", "two", "one"])
    }

    @Test func ignoresMailWithoutMessageID() async throws {
        let mailbox = FakeJunk([message("")])
        try await run(mailbox)
        #expect(await mailbox.read.isEmpty)
    }

    @Test func aDamagedLedgerStopsTheReview() async throws {
        try Data("[".utf8).write(to: ledgerURL)
        let mailbox = FakeJunk([message("one")])
        await #expect(throws: (any Error).self) { try await run(mailbox) }
        #expect(await mailbox.moved.isEmpty)
    }

    @Test(arguments: [
        ("\"TikTok\" <Notify@TikTok.example>", "notify@tiktok.example"),
        ("\"a <b@c>\" <d@e>", "d@e"),
        (" plain@example.com ", "plain@example.com"),
        ("", nil),
    ] as [(String, String?)])
    func senderAddress(sender: String, expected: String?) {
        #expect(DecisionRecord(from: sender, subject: "", outcome: .failed(reason: "")).senderAddress == expected)
    }
}
