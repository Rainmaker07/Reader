import Foundation

/// MangaDex via its official public API (https://api.mangadex.org/docs).
final class MangaDexSource: MangaSource, @unchecked Sendable {
    static let sourceId = "mangadex"
    private let api = URL(string: "https://api.mangadex.org")!
    private let pageSize = 24

    let info = SourceInfo(
        id: MangaDexSource.sourceId, name: "MangaDex", version: "1.0", language: "en",
        iconURL: URL(string: "https://mangadex.org/favicon.ico"), kind: .builtin,
        summary: "Official MangaDex API.", website: URL(string: "https://mangadex.org"))

    var language: String { UserDefaults.standard.string(forKey: "mangadex.language") ?? "en" }
    var showSuggestive: Bool { UserDefaults.standard.bool(forKey: "content.showMature") }

    private var ratings: [URLQueryItem] {
        var r = ["safe"]
        if showSuggestive { r.append("suggestive") }
        return r.map { URLQueryItem(name: "contentRating[]", value: $0) }
    }

    /// MangaDex's image servers redirect browser-style User-Agents to a challenge page,
    /// so covers and chapter pages must identify as the app, like the API requests do.
    static let userAgent = "Reader-iOS/0.1"

    func imageHeaders(for url: URL) async -> [String: String] {
        ["User-Agent": Self.userAgent]
    }

    func search(query: String, page: Int, next: String?) async throws -> SearchResults {
        var items: [URLQueryItem] = [
            .init(name: "limit", value: "\(pageSize)"),
            .init(name: "offset", value: "\((page - 1) * pageSize)"),
            // Lists only show the cover and title, so the author lookup waits for the details page.
            .init(name: "includes[]", value: "cover_art"),
            .init(name: "hasAvailableChapters", value: "true"),
            .init(name: "availableTranslatedLanguage[]", value: language),
        ] + ratings
        if query.isEmpty {
            items.append(.init(name: "order[followedCount]", value: "desc"))
        } else {
            items.append(.init(name: "title", value: query))
            items.append(.init(name: "order[relevance]", value: "desc"))
        }
        let list: MDList<MDManga> = try await get("manga", items)
        let mapped = list.data.map(map)
        return SearchResults(items: mapped, hasMore: list.offset + list.limit < list.total, next: nil)
    }

    func mangaDetails(_ manga: Manga) async throws -> Manga {
        let result: MDEntity<MDManga> = try await get("manga/\(manga.id)", [
            .init(name: "includes[]", value: "cover_art"),
            .init(name: "includes[]", value: "author"),
            .init(name: "includes[]", value: "artist"),
        ])
        return manga.merged(with: map(result.data))
    }

    func chapters(for manga: Manga) async throws -> [Chapter] {
        var all: [Chapter] = []
        var offset = 0
        while true {
            let list: MDList<MDChapter> = try await get("manga/\(manga.id)/feed", [
                .init(name: "limit", value: "500"),
                .init(name: "offset", value: "\(offset)"),
                .init(name: "translatedLanguage[]", value: language),
                .init(name: "order[volume]", value: "desc"),
                .init(name: "order[chapter]", value: "desc"),
                .init(name: "includes[]", value: "scanlation_group"),
                .init(name: "contentRating[]", value: "safe"),
                .init(name: "contentRating[]", value: "suggestive"),
                .init(name: "contentRating[]", value: "erotica"),
            ])
            for c in list.data where c.attributes.externalUrl == nil && (c.attributes.pages ?? 1) > 0 {
                let group = c.relationships?.first { $0.type == "scanlation_group" }?.attributes?.name
                all.append(Chapter(
                    id: c.id,
                    title: c.attributes.title,
                    number: c.attributes.chapter.flatMap(Double.init),
                    volume: c.attributes.volume.flatMap(Double.init),
                    date: c.attributes.publishAt.flatMap(Self.parseDate),
                    scanlator: group,
                    language: c.attributes.translatedLanguage,
                    url: URL(string: "https://mangadex.org/chapter/\(c.id)")))
            }
            offset += list.limit
            if offset >= list.total || list.data.isEmpty { break }
        }
        return all
    }

    func pages(for manga: Manga, chapter: Chapter) async throws -> [Page] {
        let server: MDAtHome = try await get("at-home/server/\(chapter.id)", [])
        return server.chapter.data.compactMap {
            URL(string: "\(server.baseUrl)/data/\(server.chapter.hash)/\($0)").map { Page.remote($0, headers: [:]) }
        }
    }

    // MARK: - Networking

    private func get<T: Decodable>(_ path: String, _ query: [URLQueryItem]) async throws -> T {
        var components = URLComponents(url: api.appending(path: path), resolvingAgainstBaseURL: false)!
        if !query.isEmpty { components.queryItems = query }
        var request = URLRequest(url: components.url!)
        request.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
        let response = try await HTTP.send(request)
        guard (200..<300).contains(response.status) else { throw SourceError("MangaDex returned HTTP \(response.status)") }
        return try JSONDecoder().decode(T.self, from: response.data)
    }

    private func map(_ m: MDManga) -> Manga {
        let a = m.attributes
        let title = a.title.values[language] ?? a.title.values["en"] ?? a.title.values.values.first
            ?? a.altTitles?.compactMap { $0["en"] }.first ?? "Untitled"
        let coverFile = m.relationships?.first { $0.type == "cover_art" }?.attributes?.fileName
        let author = m.relationships?.filter { $0.type == "author" }.compactMap { $0.attributes?.name }.joined(separator: ", ")
        let artist = m.relationships?.filter { $0.type == "artist" }.compactMap { $0.attributes?.name }.joined(separator: ", ")
        return Manga(
            sourceId: Self.sourceId, id: m.id, title: title,
            coverURL: coverFile.flatMap { URL(string: "https://uploads.mangadex.org/covers/\(m.id)/\($0).512.jpg") },
            author: author?.isEmpty == false ? author : nil,
            artist: artist?.isEmpty == false ? artist : nil,
            summary: a.description?.values[language] ?? a.description?.values["en"],
            status: PublishingStatus(fuzzy: a.status),
            tags: a.tags?.compactMap { $0.attributes.name["en"] } ?? [],
            url: URL(string: "https://mangadex.org/title/\(m.id)"),
            isNSFW: a.contentRating == "erotica" || a.contentRating == "pornographic",
            viewer: nil)
    }

    private static func parseDate(_ s: String) -> Date? {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f.date(from: s)
    }
}

// MARK: - API models

private struct MDList<T: Decodable>: Decodable {
    let data: [T]
    let limit: Int
    let offset: Int
    let total: Int
}

private struct MDEntity<T: Decodable>: Decodable { let data: T }

private struct MDRelationship: Decodable {
    let id: String
    let type: String
    let attributes: Attributes?
    struct Attributes: Decodable {
        let fileName: String?
        let name: String?
    }
}

private struct MDManga: Decodable {
    let id: String
    let attributes: Attributes
    let relationships: [MDRelationship]?
    struct Attributes: Decodable {
        let title: LenientMap
        let altTitles: [[String: String]]?
        let description: LenientMap?
        let status: String?
        let contentRating: String?
        let tags: [Tag]?
    }
    struct Tag: Decodable {
        let attributes: TagAttributes
        struct TagAttributes: Decodable { let name: [String: String] }
    }
}

private struct MDChapter: Decodable {
    let id: String
    let attributes: Attributes
    let relationships: [MDRelationship]?
    struct Attributes: Decodable {
        let title: String?
        let volume: String?
        let chapter: String?
        let pages: Int?
        let translatedLanguage: String?
        let externalUrl: String?
        let publishAt: String?
    }
}

private struct MDAtHome: Decodable {
    let baseUrl: String
    let chapter: ChapterData
    struct ChapterData: Decodable {
        let hash: String
        let data: [String]
    }
}

/// MangaDex sends `[]` instead of `{}` for empty localized maps.
private struct LenientMap: Decodable {
    let values: [String: String]
    init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        values = (try? c.decode([String: String].self)) ?? [:]
    }
}
