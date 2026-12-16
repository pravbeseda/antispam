import Foundation
import Testing
@testable import AntispamCore

private actor FakeMail: JunkMailbox {
    enum Move: Equatable {
        case stays
        /// Gmail ignores the Inbox label of a fresh copy, which shows only once Mail has synced.
        case fallsIntoArchive(afterSyncs: Int, inInboxUntilThen: Bool = true)
        case ignored
    }

    private(set) var junk: [JunkMessage]
    private(set) var inbox: [JunkMessage] = []
    private(set) var archive: [JunkMessage] = []
    private(set) var moved: [JunkMessage] = []
    private(set) var read: [JunkMessage] = []
    private(set) var syncs = 0
    private var falling: [(message: JunkMessage, syncsLeft: Int)] = []
    private var failingMoves: Int
    private var failingSyncs: Int
    private var failingArchiveMoves: Int
    private let unreadable: Set<String>
    private let move: Move

    init(
        _ junk: [JunkMessage], move: Move = .stays, unreadable: Set<String> = [],
        failingMoves: Int = 0, failingSyncs: Int = 0, failingArchiveMoves: Int = 0
    ) {
        self.junk = junk
        self.move = move
        self.unreadable = unreadable
        self.failingMoves = failingMoves
        self.failingSyncs = failingSyncs
        self.failingArchiveMoves = failingArchiveMoves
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
        guard move != .ignored else { return }
        junk.removeAll { $0 == message }
        switch move {
        case .stays, .ignored: inbox.append(message)
        case let .fallsIntoArchive(afterSyncs, inInboxUntilThen):
            falling.append((message, afterSyncs))
            if inInboxUntilThen { inbox.append(message) }
        }
    }

    func sync() throws {
        syncs += 1
        if failingSyncs > 0 {
            failingSyncs -= 1
            throw JevError.invalidResponse
        }
        falling = falling.map { ($0.message, $0.syncsLeft - 1) }
        for (message, _) in falling.filter({ $0.syncsLeft == 0 }) {
            inbox.removeAll { $0 == message }
            archive.append(message)
        }
        falling.removeAll { $0.syncsLeft == 0 }
    }

    func inboxMessageIDs(account: String) -> Set<String> {
        Set(inbox.filter { $0.account == account }.map(\.messageID))
    }

    func moveFromArchiveToInbox(account: String, messageID: String) -> Bool {
        guard let index = archive.firstIndex(where: { $0.account == account && $0.messageID == messageID }) else { return false }
        if failingArchiveMoves > 0 {
            failingArchiveMoves -= 1
        } else {
            inbox.append(archive.remove(at: index))
        }
        return true
    }

    func receive(_ messages: JunkMessage...) { junk.append(contentsOf: messages) }

    func emptyInbox() { inbox = [] }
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
        _ mailbox: FakeMail, moving: Bool = true, threshold: Double = 0.9,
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
        let mailbox = FakeMail([message("one")])
        let summary = try await run(mailbox)

        #expect(await mailbox.moved.map(\.messageID) == ["one"])
        #expect(summary.failures.isEmpty)
        let record = try #require(summary.records.first)
        #expect(record.from == "Shop <News@shop.example>")
        #expect(record.subject == "one")
        #expect(record.outcome == .classified(Classification(category: .legit, confidence: 0.95), .movingToInbox))
        #expect(try await actions() == [.movingToInbox])
    }

    @Test(arguments: [(SpamCategory.legit, 0.89), (.promo, 0.99), (.spam, 0.5), (.phishing, 0.5)])
    func leavesEverythingElseInJunk(category: SpamCategory, confidence: Double) async throws {
        let mailbox = FakeMail([message("one")])
        try await run(mailbox, category, confidence)

        #expect(await mailbox.moved.isEmpty)
        #expect(try await actions() == [SpamAction.none])
    }

    @Test func onlySuggestsUntilMovingIsOnThenMovesWithoutJudgingAgain() async throws {
        // More messages than the decisions table of the extension keeps.
        let mailbox = FakeMail((0..<250).map { message("\($0)") })
        try await run(mailbox, moving: false)
        #expect(await mailbox.moved.isEmpty)
        #expect(try await actions() == Array(repeating: .suggestInbox, count: 250))

        try await run(mailbox, .spam)
        #expect(await mailbox.moved.count == 250)
        #expect(await mailbox.read.count == 250)
    }

    @Test func aSuggestionBelowARaisedThresholdStays() async throws {
        let mailbox = FakeMail([message("one")])
        try await run(mailbox, moving: false)
        try await run(mailbox, threshold: 0.97)

        #expect(await mailbox.moved.isEmpty)
    }

    @Test func puttingAMessageBackKeepsItsSenderInJunk() async throws {
        let mailbox = FakeMail([message("one")])
        try await run(mailbox)
        await mailbox.receive(message("suggested"))
        try await run(mailbox, moving: false)

        await mailbox.receive(message("one"), message("new", from: "news@SHOP.example"), message("bank", from: "bank@example.com"))
        let summary = try await run(mailbox)
        try await run(mailbox)

        #expect(await mailbox.moved.map(\.messageID) == ["one", "bank"])
        #expect(await mailbox.read.map(\.messageID) == ["one", "suggested", "bank"])
        #expect(summary.records.map(\.action) == [.keepInJunk, .movingToInbox])
    }

    @Test func aCopyInAnotherAccountIsNotAPutBackMessage() async throws {
        let mailbox = FakeMail([message("one", account: "work")])
        try await run(mailbox)
        await mailbox.receive(message("one", account: "home"))
        try await run(mailbox)

        #expect(await mailbox.moved.map(\.account) == ["work", "home"])
    }

    @Test func aFailedMoveIsRetriedWithoutJudgingAgain() async throws {
        let mailbox = FakeMail([message("one")], failingMoves: 1)
        #expect(try await run(mailbox).failures.count == 1)
        #expect(try await run(mailbox).failures.isEmpty)

        #expect(await mailbox.moved.count == 1)
        #expect(await mailbox.read.count == 1)
    }

    @Test func aMoveThatMailDidNotCarryOutDoesNotRejectTheSender() async throws {
        let mailbox = FakeMail([message("one")], move: .ignored)
        for _ in 1...2 {
            #expect(try await run(mailbox).failures.count == 1)
            #expect(try await actions() == [.suggestInbox])
        }
        #expect(await mailbox.moved.count == 2)
    }

    @Test func aMessageThatGmailLeftInTheArchiveIsMovedAgain() async throws {
        let mailbox = FakeMail([message("one")], move: .fallsIntoArchive(afterSyncs: 1))
        let summary = try await run(mailbox)

        #expect(summary.failures.isEmpty)
        #expect(summary.records.map(\.action) == [.movingToInbox, .moveToInbox])
        #expect(await mailbox.inbox.map(\.messageID) == ["one"])
        #expect(try await actions() == [.moveToInbox])
    }

    @Test(arguments: [true, false])
    func aSlowSyncDoesNotLeaveTheMessageInTheArchive(inInboxUntilThen: Bool) async throws {
        let mailbox = FakeMail([message("one")], move: .fallsIntoArchive(afterSyncs: 2, inInboxUntilThen: inInboxUntilThen))
        #expect(try await run(mailbox).failures.isEmpty)
        #expect(try await actions() == [.movingToInbox])

        // Even with moving turned off in between: the message is in neither Junk nor the Inbox.
        #expect(try await run(mailbox, moving: false).failures.isEmpty)
        #expect(await mailbox.inbox.map(\.messageID) == ["one"])
        #expect(try await actions() == [.moveToInbox])
    }

    @Test func aMoveIsFinishedByTheNextRun() async throws {
        let interrupted = FakeMail([message("one")], move: .fallsIntoArchive(afterSyncs: 1), failingSyncs: 1)
        let stubborn = FakeMail([message("two")], move: .fallsIntoArchive(afterSyncs: 1), failingArchiveMoves: 1)
        for mailbox in [interrupted, stubborn] {
            #expect(try await run(mailbox).failures.count == 1)
            #expect(try await actions().first == .movingToInbox)
            #expect(try await run(mailbox).failures.isEmpty)
            #expect(await mailbox.inbox.count == 1)
            #expect(try await actions().first == .moveToInbox)
        }
    }

    @Test func puttingAMessageBackBeforeTheMoveIsConfirmedCounts() async throws {
        let mailbox = FakeMail([message("one")])
        try await run(mailbox)
        #expect(try await actions() == [.movingToInbox])
        await mailbox.receive(message("one"))
        try await run(mailbox)

        #expect(await mailbox.moved.count == 1)
        #expect(try await actions() == [.keepInJunk])
    }

    @Test func aMessageTheUserRemovedMeanwhileIsLeftAlone() async throws {
        let mailbox = FakeMail([message("one")])
        try await run(mailbox)
        await mailbox.emptyInbox()
        #expect(try await run(mailbox).failures.isEmpty)
        #expect(try await actions() == [.moveToInbox])
    }

    @Test func waitsForMailOnlyWhileAMoveIsUnconfirmed() async throws {
        let mailbox = FakeMail([message("one")])
        for (moving, syncs) in [(false, 0), (true, 1), (true, 2), (true, 2)] {
            try await run(mailbox, moving: moving)
            #expect(await mailbox.syncs == syncs)
        }
        #expect(try await actions() == [.moveToInbox])
    }

    @Test func skipsMailSeenOnArrival() async throws {
        try await seenOnArrival.add("one")
        let mailbox = FakeMail([message("one")])
        try await run(mailbox)

        #expect(await mailbox.read.isEmpty)
    }

    @Test func anUnreadableMessageIsReportedAndRetried() async throws {
        let mailbox = FakeMail([message("one"), message("two")], unreadable: ["one"])
        for _ in 1...2 {
            #expect(try await run(mailbox, .spam).failures.count == 1)
        }
        #expect(await mailbox.read.map(\.messageID) == ["one", "two", "one"])
    }

    @Test func ignoresMailWithoutMessageID() async throws {
        let mailbox = FakeMail([message("")])
        try await run(mailbox)
        #expect(await mailbox.read.isEmpty)
    }

    @Test func aDamagedLedgerStopsTheReview() async throws {
        try Data("[".utf8).write(to: ledgerURL)
        let mailbox = FakeMail([message("one")])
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
