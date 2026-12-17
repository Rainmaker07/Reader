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
        else if t.contains("cancel") || t.contains("dropped") { self = .cancelled }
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

extension Double {
    var cleanNumber: String {
        truncatingRemainder(dividingBy: 1) == 0 ? String(Int(self)) : String(format: "%g", self)
    }
}
