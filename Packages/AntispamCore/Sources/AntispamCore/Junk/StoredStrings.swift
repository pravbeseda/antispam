import Foundation

/// A set of strings in a JSON file, oldest first. Unlike a decision log, which is cut to the newest records,
/// it has to remember what it holds for as long as mail can stay in Junk.
public actor StoredStrings {
    private let fileURL: URL
    private let limit: Int

    public init(fileURL: URL, limit: Int = 10_000) {
        self.fileURL = fileURL
        self.limit = limit
    }

    public func values() throws -> [String] {
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return [] }
        return try JSONDecoder().decode([String].self, from: Data(contentsOf: fileURL))
    }

    /// Returns the strings that were not there yet.
    @discardableResult
    public func add(_ candidates: [String]) throws -> [String] {
        let stored = try values()
        var known = Set(stored)
        let new = candidates.filter { known.insert($0).inserted }
        if !new.isEmpty {
            try JSONEncoder().encode((stored + new).suffix(limit)).write(to: fileURL, options: .atomic)
        }
        return new
    }
}
