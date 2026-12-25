import Foundation

/// Matching for the command palette (Cmd+K).
public enum PaletteMatcher {
    private static func fold(_ s: String) -> String {
        s.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
    }

    /// Nil when `text` does not match; higher is better. Every typed word must occur: at a word
    /// start, inside a word, or (one word only) as letters in order.
    public static func score(_ query: String, _ text: String) -> Int? {
        let words = fold(query).split(separator: " ").map(String.init)
        guard !words.isEmpty else { return 0 }
        let target = fold(text)
        var total = 0
        for word in words {
            if target.hasPrefix(word) {
                total += 100
            } else if let range = target.range(of: word) {
                let before = target[target.index(before: range.lowerBound)]
                total += before.isLetter || before.isNumber ? 40 : 80
            } else if words.count == 1, word.count > 1 {
                var rest = target[...]
                for ch in word {
                    guard let i = rest.firstIndex(of: ch) else { return nil }
                    rest = rest[rest.index(after: i)...]
                }
                total += 10
            } else {
                return nil
            }
        }
        // Of equal matches the shorter text is the closer one.
        return total * 100 - min(99, text.count)
    }
}

/// Folders visited (for the palette) and the shelf, kept between runs in one small file.
public struct QuickAccessData: Codable, Equatable, Sendable {
    /// Newest first.
    public var recentFolders: [String] = []
    public var shelf: [String] = []

    public init() {}

    public mutating func visited(_ path: String) {
        guard path != "/", recentFolders.first != path else { return }
        recentFolders.removeAll { $0 == path }
        recentFolders.insert(path, at: 0)
        if recentFolders.count > 300 { recentFolders.removeLast(recentFolders.count - 300) }
    }

    /// Returns how many were not on the shelf yet.
    @discardableResult
    public mutating func addToShelf(_ paths: [String]) -> Int {
        let new = paths.filter { !shelf.contains($0) }
        shelf += new
        return new.count
    }

    /// Next to the configuration: config.json -> config.quick.json
    static var fileURL: URL {
        URL(fileURLWithPath: PersistenceManager.defaultConfigFilePath).deletingPathExtension().appendingPathExtension("quick.json")
    }

    static func load() -> QuickAccessData {
        guard let data = try? Data(contentsOf: fileURL), let saved = try? JSONDecoder().decode(QuickAccessData.self, from: data) else { return .init() }
        return saved
    }

    func save() throws {
        try JSONEncoder().encode(self).write(to: Self.fileURL, options: .atomic)
    }
}
