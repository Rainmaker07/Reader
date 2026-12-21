import CryptoKit
import Foundation
import UIKit

/// Keeps the first page of recent searches and listings on disk, so they show up instantly next time
/// while a fresh copy loads in the background. Works for every source.
actor SearchCache {
    static let shared = SearchCache()

    struct Entry: Codable, Sendable {
        var date: Date
        var items: [Manga]
        var hasMore: Bool
        var next: String?
    }

    private let maxAge: TimeInterval = 14 * 24 * 3600
    private let maxFiles = 300
    private var writes = 0

    private let root: URL = {
        let url = URL.cachesDirectory.appending(path: "SearchCache", directoryHint: .isDirectory)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }()

    /// A stable key (Swift's own hashing changes every launch, so build the text by hand).
    nonisolated static func key(source: String, query: String, listing: String?, filters: FilterSelection, page: Int) -> String {
        let f = filters.values.keys.sorted().map { "\($0)=\(filters.values[$0]!)" }.joined(separator: ";")
        return "\(source)|\(query.lowercased())|\(listing ?? "-")|\(f)|\(page)"
    }

    private func file(_ key: String) -> URL {
        let hash = SHA256.hash(data: Data(key.utf8)).prefix(16).map { String(format: "%02x", $0) }.joined()
        return root.appending(path: "\(hash).json")
    }

    func get(_ key: String) -> Entry? {
        guard let data = try? Data(contentsOf: file(key)),
              let entry = try? JSONDecoder.iso.decode(Entry.self, from: data),
              Date.now.timeIntervalSince(entry.date) < maxAge else { return nil }
        return entry
    }

    func set(_ key: String, items: [Manga], hasMore: Bool, next: String?) {
        guard !items.isEmpty else { return }
        let entry = Entry(date: .now, items: items, hasMore: hasMore, next: next)
        guard let data = try? JSONEncoder.iso.encode(entry) else { return }
        try? data.write(to: file(key), options: .atomic)
        writes += 1
        if writes % 20 == 0 { trim() }
    }

    func clear() {
        try? FileManager.default.removeItem(at: root)
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    private func trim() {
        let keys: [URLResourceKey] = [.contentModificationDateKey]
        guard let files = try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: keys),
              files.count > maxFiles else { return }
        let sorted = files.sorted {
            ((try? $0.resourceValues(forKeys: Set(keys)).contentModificationDate) ?? .distantPast)
                < ((try? $1.resourceValues(forKeys: Set(keys)).contentModificationDate) ?? .distantPast)
        }
        for url in sorted.prefix(files.count - maxFiles * 3 / 4) { try? FileManager.default.removeItem(at: url) }
    }
}

/// A tiny in-memory image cache that can be read without waiting, so covers already seen appear on the first frame.
enum ThumbnailCache {
    private static let cache: NSCache<NSString, UIImage> = {
        let c = NSCache<NSString, UIImage>()
        c.totalCostLimit = 96 << 20
        return c
    }()

    private static func key(_ url: URL, _ size: CGFloat) -> NSString { "\(Int(size))|\(url.absoluteString)" as NSString }

    static func clear() { cache.removeAllObjects() }

    static func peek(_ url: URL?, size: CGFloat) -> UIImage? {
        url.flatMap { cache.object(forKey: key($0, size)) }
    }

    static func store(_ image: UIImage, for url: URL, size: CGFloat) {
        cache.setObject(image, forKey: key(url, size), cost: Int(image.size.width * image.size.height * image.scale * image.scale * 4))
    }
}
