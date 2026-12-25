import Foundation

/// Translated pages, kept so a chapter that was translated once opens translated. Sealed when the library is encrypted.
enum TranslationStore {
    private final class Box {
        let bubbles: [TranslatedBubble]
        init(_ bubbles: [TranslatedBubble]) { self.bubbles = bubbles }
    }

    nonisolated(unsafe) private static let memory: NSCache<NSString, Box> = {
        let c = NSCache<NSString, Box>()
        c.countLimit = 500
        return c
    }()

    private static let limit = 4000

    private static let root: URL = {
        let url = URL.cachesDirectory.appending(path: "Translations", directoryHint: .isDirectory)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        trim(url)
        return url
    }()

    private static func file(_ key: String) -> URL {
        root.appending(path: "\(CoverStore.digest(Data(key.utf8))).page")
    }

    static func peek(_ key: String) -> [TranslatedBubble]? { memory.object(forKey: key as NSString)?.bubbles }

    static func keep(_ bubbles: [TranslatedBubble], for key: String) { memory.setObject(Box(bubbles), forKey: key as NSString) }

    static func load(_ key: String) async -> [TranslatedBubble]? {
        let saved = await Task.detached(priority: .userInitiated) { () -> [TranslatedBubble]? in
            guard let data = try? FileVault.read(file(key)) else { return nil }
            return try? JSONDecoder().decode([TranslatedBubble].self, from: data)
        }.value
        if let saved { keep(saved, for: key) }
        return saved
    }

    static func save(_ bubbles: [TranslatedBubble], for key: String, sealing: FileVault.Sealing?) {
        keep(bubbles, for: key)
        guard let data = try? JSONEncoder().encode(bubbles) else { return }
        try? FileVault.write(data, to: file(key), sealing: sealing)
    }

    static func forget() { memory.removeAllObjects() }

    static func removeAll() {
        forget()
        try? FileManager.default.removeItem(at: root)
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    private static func trim(_ folder: URL) {
        let fm = FileManager.default
        let files = (try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        guard files.count > limit else { return }
        func changed(_ url: URL) -> Date {
            (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
        }
        for old in files.map({ ($0, changed($0)) }).sorted(by: { $0.1 < $1.1 }).prefix(files.count - limit) {
            try? fm.removeItem(at: old.0)
        }
    }
}
