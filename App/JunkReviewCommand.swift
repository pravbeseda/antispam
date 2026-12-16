import AntispamCore
import Foundation
import os

/// One pass over Junk without any UI; a LaunchAgent starts it every 30 minutes.
@MainActor
enum JunkReviewCommand {
    static let argument = "--review-junk"

    private static let logger = Logger(subsystem: "com.kalugaman.antispam", category: "junk-review")

    static func run() async -> Int32 {
        guard MailJunkMailbox.isMailRunning else {
            logger.notice("Junk review skipped: Mail is not running")
            return 0
        }
        do {
            let summary = try await review()
            for record in summary.records {
                guard case let .classified(classification, action) = record.outcome else { continue }
                logger.notice("\(classification.category.rawValue, privacy: .public) \(classification.confidence, format: .fixed(precision: 2), privacy: .public) -> \(action.rawValue, privacy: .public) | \(record.from, privacy: .public) | \(record.subject, privacy: .public)")
            }
            for sender in summary.newlyRejected {
                logger.notice("Put back into Junk, so its sender stays there: \(sender, privacy: .public)")
            }
            // The summary comes last: the watchdog reads the latest line.
            if let failure = summary.failures.first {
                logger.error("Junk review failed: \(failure, privacy: .public) | \(summary.failures.count, privacy: .public) messages")
                return 1
            }
            logger.notice("Junk review: \(summary.records.count, privacy: .public) messages")
            return 0
        } catch {
            logger.error("Junk review failed: \(String(describing: error), privacy: .public)")
            return 1
        }
    }

    private static func review() async throws -> JunkReview.Summary {
        guard let settings = SharedSettings(), let apiKey = settings.apiKey, !apiKey.isEmpty else {
            throw MailJunkMailbox.ScriptError(description: "No API key in shared settings")
        }
        let client = JevClient(apiKey: apiKey)
        return try await JunkReview(
            mailbox: MailJunkMailbox(),
            policy: SpamPolicy(threshold: settings.threshold),
            log: DecisionLog(fileURL: settings.junkLogURL),
            newMailLog: DecisionLog(fileURL: settings.decisionLogURL),
            judged: StoredStrings(fileURL: settings.judgedMessagesURL),
            rejectedSenders: StoredStrings(fileURL: settings.rejectedSendersURL),
            classify: client.classify
        ).run(moving: settings.movesGoodMailFromJunk)
    }
}
