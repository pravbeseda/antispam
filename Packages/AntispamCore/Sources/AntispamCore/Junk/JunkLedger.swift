import Foundation

/// The newest decision about every message the review has judged. Unlike `DecisionLog` it is never cut:
/// a forgotten message would be judged again, and a forgotten move would hide that the user put it back.
public actor JunkLedger {
    private let fileURL: URL

    public init(fileURL: URL) {
        self.fileURL = fileURL
    }

    public func newestFirst() throws -> [DecisionRecord] {
        try records().values.sorted { $0.date > $1.date }
    }

    func records() throws -> [String: DecisionRecord] {
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return [:] }
        return try JSONDecoder().decode([String: DecisionRecord].self, from: Data(contentsOf: fileURL))
    }

    func unconfirmedMoves() throws -> [(key: JunkMessage.Key, record: DecisionRecord)] {
        try records().compactMap { key, record in
            guard record.action == .movingToInbox, let key = JunkMessage.Key(key) else { return nil }
            return (key, record)
        }
    }

    @discardableResult
    func save(_ record: DecisionRecord, for key: JunkMessage.Key) throws -> DecisionRecord {
        var all = try records()
        all[key.description] = record
        try JSONEncoder().encode(all).write(to: fileURL, options: .atomic)
        return record
    }
}
