import Foundation

enum SourceKind: String, Codable, Sendable {
    case builtin, paperback, aidoku

    var label: String {
        switch self {
        case .builtin: "Built-in"
        case .paperback: "Paperback"
        case .aidoku: "Aidoku"
        }
    }
}

struct SourceInfo: Identifiable, Hashable, Codable, Sendable {
    var id: String
    var name: String
    var version: String
    var language: String?
    var iconURL: URL?
    var kind: SourceKind
    var isNSFW: Bool = false
    var summary: String?
    var website: URL?
}

/// Every source — built-in, JavaScript or WebAssembly — is exposed to the UI through this protocol.
protocol MangaSource: AnyObject, Sendable {
    var info: SourceInfo { get }

    /// Search (or list popular titles when `query` is empty).
    func search(query: String, page: Int, next: String?) async throws -> SearchResults
    func mangaDetails(_ manga: Manga) async throws -> Manga
    func chapters(for manga: Manga) async throws -> [Chapter]
    /// Both of the above from one visit to the site. `nil` when the source answers them separately.
    func detailsAndChapters(for manga: Manga) async throws -> (details: Manga, chapters: [Chapter])?
    func pages(for manga: Manga, chapter: Chapter) async throws -> [Page]
    /// Headers the source wants attached when images are downloaded (referer, cookies…).
    func imageHeaders(for url: URL) async -> [String: String]
    /// Lets a source fetch and post-process a page image itself. `nil` means "use a plain request".
    func loadImage(url: URL, context: [String: String]?) async throws -> Data?

    /// Named lists such as "Latest" or "Popular". Empty when the source only has search.
    func listings() async -> [SourceListing]
    func listing(_ listing: SourceListing, page: Int) async throws -> SearchResults
    /// Filters offered next to search.
    func filters() async -> [SourceFilter]
    func search(query: String, page: Int, next: String?, filters: FilterSelection) async throws -> SearchResults
    /// A landing page made of rows of titles. `nil` when the source has none.
    func home() async throws -> SourceHome?
    /// Preferences the source declares.
    var settings: SourceSettings? { get }
    var supportsHome: Bool { get }
}

extension MangaSource {
    func detailsAndChapters(for manga: Manga) async throws -> (details: Manga, chapters: [Chapter])? { nil }
    func imageHeaders(for url: URL) async -> [String: String] { [:] }
    func loadImage(url: URL, context: [String: String]?) async throws -> Data? { nil }
    func listings() async -> [SourceListing] { [] }
    func listing(_ listing: SourceListing, page: Int) async throws -> SearchResults {
        throw SourceError("This source has no listings")
    }
    func filters() async -> [SourceFilter] { [] }
    func search(query: String, page: Int, next: String?, filters: FilterSelection) async throws -> SearchResults {
        try await search(query: query, page: page, next: next)
    }
    func home() async throws -> SourceHome? { nil }
    var settings: SourceSettings? { nil }
    var supportsHome: Bool { false }
}

struct SourceError: LocalizedError {
    var message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}
