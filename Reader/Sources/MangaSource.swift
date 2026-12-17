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
    func pages(for manga: Manga, chapter: Chapter) async throws -> [Page]
    /// Headers the source wants attached when images are downloaded (referer, cookies…).
    func imageHeaders(for url: URL) async -> [String: String]
    /// Lets a source fetch and post-process a page image itself. `nil` means "use a plain request".
    func loadImage(url: URL, context: [String: String]?) async throws -> Data?
}

extension MangaSource {
    func imageHeaders(for url: URL) async -> [String: String] { [:] }
    func loadImage(url: URL, context: [String: String]?) async throws -> Data? { nil }
}

struct SourceError: LocalizedError {
    var message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}
