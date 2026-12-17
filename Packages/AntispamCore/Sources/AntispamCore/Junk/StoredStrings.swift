import Foundation

/// A set of strings in a JSON file.
// shortcut: never trimmed and rewritten on every new string, fine for tens of thousands of Message-IDs;
// prune by age if writing it ever becomes slow.
public actor StoredStrings {
    private let fileURL: URL

    public init(fileURL: URL) {
        self.fileURL = fileURL
    }

    public func values() throws -> Set<String> {
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return [] }
        return try JSONDecoder().decode(Set<String>.self, from: Data(contentsOf: fileURL))
    }

    public func add(_ string: String) throws {
        var all = try values()
        guard all.insert(string).inserted else { return }
        try JSONEncoder().encode(all).write(to: fileURL, options: .atomic)
    }
}
