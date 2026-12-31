import CryptoKit
import Foundation

/// A series as reported by a source. Plain value type shared by every source runtime.
struct Manga: Identifiable, Hashable, Codable, Sendable {
    var sourceId: String
    var id: String
    var title: String
    var coverURL: URL?
    var author: String?
    var artist: String?
    var summary: String?
    var status: PublishingStatus = .unknown
    var tags: [String] = []
    var url: URL?
    var isNSFW: Bool = false
    var viewer: ReadingMode? = nil

    /// Stable key across sources, used for persistence.
    var key: String { "\(sourceId)|\(id)" }

    func merged(with other: Manga) -> Manga {
        var m = self
        if !other.title.isEmpty { m.title = other.title }
        m.coverURL = other.coverURL ?? coverURL
        m.author = other.author ?? author
        m.artist = other.artist ?? artist
        m.summary = other.summary ?? summary
        if other.status != .unknown { m.status = other.status }
        if !other.tags.isEmpty { m.tags = other.tags }
        m.url = other.url ?? url
        m.isNSFW = other.isNSFW || isNSFW
        m.viewer = other.viewer ?? viewer
        return m
    }
}

enum PublishingStatus: String, Codable, Sendable {
    case unknown, ongoing, completed, cancelled, hiatus

    var label: String {
        switch self {
        case .unknown: "Unknown"
        case .ongoing: "Ongoing"
        case .completed: "Completed"
        case .cancelled: "Cancelled"
        case .hiatus: "Hiatus"
        }
    }

    init(fuzzy text: String?) {
        let t = (text ?? "").lowercased()
        if t.contains("ongoing") || t.contains("publishing") || t.contains("releasing") { self = .ongoing }
        else if t.contains("complete") || t.contains("finished") || t.contains("ended") { self = .completed }
        else if t.contains("cancel") || t.contains("dropped") || t.contains("discontinued") || t.contains("abandoned") { self = .cancelled }
        else if t.contains("hiatus") || t.contains("pause") { self = .hiatus }
        else { self = .unknown }
    }
}

struct Chapter: Identifiable, Hashable, Codable, Sendable {
    var id: String
    var title: String?
    var number: Double?
    var volume: Double?
    var date: Date?
    var scanlator: String?
    var language: String?
    var url: URL?
    /// Opaque payload a runtime may need to fetch pages (e.g. the original JS chapter object).
    var payload: String?

    var displayTitle: String {
        var parts: [String] = []
        if let volume, volume > 0 { parts.append("Vol. \(volume.cleanNumber)") }
        if let number { parts.append("Ch. \(number.cleanNumber)") }
        let head = parts.joined(separator: " ")
        if let title, !title.isEmpty {
            return head.isEmpty ? title : "\(head) – \(title)"
        }
        return head.isEmpty ? "Chapter" : head
    }
}

/// One page of a chapter. Pages can come from the network, a local archive or a PDF.
enum Page: Hashable, Sendable {
    case remote(URL, headers: [String: String])
    case archiveEntry(archive: URL, entry: String)
    case file(URL)
    case pdf(URL, index: Int)
    case data(Data)
    case text(String)
    /// Fetched through the source (custom request and/or image processing).
    case sourceImage(URL, sourceId: String, context: [String: String]?)
    /// An image inside a remote ZIP archive.
    case remoteArchiveEntry(URL, entry: String)
}

struct SearchResults: Sendable {
    var items: [Manga]
    var hasMore: Bool
    /// Opaque continuation token (Paperback metadata JSON, page number, etc).
    var next: String?
}

enum ReadingMode: String, Codable, CaseIterable, Identifiable, Sendable {
    case rightToLeft, leftToRight, vertical, webtoon

    var id: String { rawValue }
    var label: String {
        switch self {
        case .rightToLeft: "Right to Left"
        case .leftToRight: "Left to Right"
        case .vertical: "Vertical"
        case .webtoon: "Webtoon"
        }
    }
    var symbol: String {
        switch self {
        case .rightToLeft: "arrow.left.to.line"
        case .leftToRight: "arrow.right.to.line"
        case .vertical: "arrow.down.to.line"
        case .webtoon: "scroll"
        }
    }
    var isPaged: Bool { self == .rightToLeft || self == .leftToRight || self == .vertical }
}

extension Manga {
    private static let webtoonTags = ["webtoon", "long strip", "manhwa", "manhua"]

    /// Drawn as one long strip. Told by the source, or by the tags when the source says nothing about left or right.
    var isWebtoon: Bool {
        switch viewer {
        case .webtoon: true
        case .rightToLeft, .leftToRight: false
        case .vertical, nil: tags.contains { tag in
            Self.webtoonTags.contains { tag.localizedCaseInsensitiveContains($0) }
        }
        }
    }

    /// How this title opens. A webtoon always scrolls from top to bottom, whatever the settings say.
    func readingMode(default fallback: ReadingMode, sourceChooses: Bool) -> ReadingMode {
        if isWebtoon { return .webtoon }
        return (sourceChooses ? viewer : nil) ?? fallback
    }
}

extension Sequence where Element: Identifiable {
    /// Without repeats. Some sources list a title or chapter twice, which a list on screen can't show.
    /// `known` are items already shown, which are left out too.
    func uniqued(after known: [Element] = []) -> [Element] {
        var seen = Set(known.map(\.id))
        return filter { seen.insert($0.id).inserted }
    }
}

extension Double {
    var cleanNumber: String {
        // `Int(exactly:)` also covers the huge or non-finite numbers a broken source can send.
        if let whole = Int(exactly: self) { return String(whole) }
        return String(format: "%g", self)
    }

    /// Conversions that never trap: out-of-range values are clamped and NaN becomes 0.
    var clampedInt64: Int64 {
        if isNaN { return 0 }
        if self >= 9_223_372_036_854_775_807 { return .max }
        if self <= -9_223_372_036_854_775_808 { return .min }
        return Int64(self)
    }

    var clampedInt32: Int32 { Int32(clamping: clampedInt64) }
}

/// Remembers decoded titles. Lists read `entry.manga` for every row on every redraw, and JSON decoding is what
/// made those redraws slow. The stored bytes are the key, so a changed title is simply a different entry.
enum MangaCoder {
    private final class Box {
        let manga: Manga
        init(_ manga: Manga) { self.manga = manga }
    }

    /// `NSData` only hashes its first bytes, which are the same for most titles of one source.
    private final class Key: NSObject {
        let data: Data
        init(_ data: Data) { self.data = data }
        override var hash: Int { data.sampledHash }
        override func isEqual(_ object: Any?) -> Bool { (object as? Key)?.data == data }
    }

    nonisolated(unsafe) private static let cache: NSCache<Key, Box> = {
        let c = NSCache<Key, Box>()
        c.countLimit = 2000
        return c
    }()

    static func decode(_ data: Data) -> Manga? {
        let key = Key(data)
        if let hit = cache.object(forKey: key) { return hit.manga }
        guard let manga = try? JSONDecoder().decode(Manga.self, from: data) else { return nil }
        cache.setObject(Box(manga), forKey: key)
        return manga
    }

    static func clear() { cache.removeAllObjects() }
}

extension Data {
    /// The first `length` bytes of its SHA-256 in hex: the file names of the caches and downloads.
    func shortHash(_ length: Int) -> String {
        SHA256.hash(data: self).prefix(length).map { String(format: "%02x", $0) }.joined()
    }

    /// A quick hash of the length and of pieces from the start, middle and end.
    var sampledHash: Int {
        var hasher = Hasher()
        hasher.combine(count)
        let piece = 256
        if count <= piece * 3 {
            withUnsafeBytes { hasher.combine(bytes: $0) }
        } else {
            for start in [0, count / 2, count - piece] {
                withUnsafeBytes { hasher.combine(bytes: UnsafeRawBufferPointer(rebasing: $0[start..<start + piece])) }
            }
        }
        return hasher.finalize()
    }
}
