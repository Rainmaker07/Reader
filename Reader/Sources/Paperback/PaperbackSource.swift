import Foundation

/// Adapts a Paperback extension (0.6 / 0.8 / 1.0 API) to `MangaSource`.
final class PaperbackSource: MangaSource, @unchecked Sendable {
    let info: SourceInfo
    private let runtime: PaperbackRuntime
    private var ready: Task<Void, Error>?
    private var headerCache: [String: [String: String]] = [:]
    private let lock = NSLock()

    init(info: SourceInfo, bundle: String) throws {
        self.info = info
        runtime = try PaperbackRuntime(sourceId: info.id, bundle: bundle)
        ready = start()
    }

    private func start() -> Task<Void, Error> {
        let runtime = runtime, id = info.id
        return Task {
            _ = try await runtime.invoke("load", [id])
            _ = try await runtime.invoke("initialise", [])
        }
    }

    /// Waits for the extension to start. One that failed (it may load something from its site first, and the phone
    /// can be offline at launch) gets another chance the next time it is used.
    private func waitReady() async throws {
        let task = lock.withLock { () -> Task<Void, Error> in
            if let ready { return ready }
            let again = start()
            ready = again
            return again
        }
        do {
            try await task.value
        } catch {
            lock.withLock { if ready == task { ready = nil } }
            throw error
        }
    }

    private struct Tile: Decodable { let id: String; let title: String; let image: String?; let subtitle: String? }
    private struct SearchResponse: Decodable { let items: [Tile]; let metadata: JSONValue? }
    private struct Details: Decodable {
        let title: String; let image: String?; let desc: String?; let status: String?
        let author: String?; let artist: String?; let tags: [String]?; let nsfw: Bool?; let url: String?; let webtoon: Bool?
    }
    private struct ChapterDTO: Decodable {
        let id: String; let number: Double?; let volume: Double?; let title: String?
        let date: Double?; let group: String?; let lang: String?; let sortingIndex: Double?
    }
    private struct PagesDTO: Decodable { let pages: [String]; let html: String? }

    // MARK: Cloudflare

    private struct Bypass: Decodable { let url: String? }

    /// Sources signal a Cloudflare block with an error mentioning it ("CLOUDFLARE BYPASS ERROR").
    private static func isCloudflareError(_ error: Error) -> Bool {
        let text = error.localizedDescription
        return ["cloudflare", "waf", "captcha", "challenge"].contains { text.localizedCaseInsensitiveContains($0) }
    }

    /// Runs `operation`; if the source reports a Cloudflare block, opens the page the source names
    /// (or its website) in the web view, hands the cookies back to the source and tries once more.
    private func recovering<T>(_ operation: () async throws -> T) async throws -> T {
        do {
            return try await operation()
        } catch {
            guard Self.isCloudflareError(error), await solveChallenge() else { throw error }
            return try await operation()
        }
    }

    private func solveChallenge() async -> Bool {
        let bypass = (try? await runtime.decode(Bypass?.self, "cloudflare", [])) ?? nil
        guard let url = bypass?.url.flatMap(Self.url) ?? SiteMemory.website(for: info), await CloudflareSolver.shared.solveManually(url: url) else {
            return false
        }
        let cookies = (HTTPCookieStorage.shared.cookies(for: url) ?? []).map { cookie in
            ["name": cookie.name, "value": cookie.value, "domain": cookie.domain, "path": cookie.path]
        }
        _ = try? await runtime.invoke("saveCookies", [cookies])
        // Image headers can carry the old cookies.
        lock.withLock { headerCache = [:] }
        return true
    }

    func search(query: String, page: Int, next: String?) async throws -> SearchResults {
        try await recovering { try await searchOnce(query: query, page: page, next: next) }
    }

    private func searchOnce(query: String, page: Int, next: String?) async throws -> SearchResults {
        try await waitReady()
        let metadata: Any? = next.flatMap { try? JSONSerialization.jsonObject(with: Data($0.utf8), options: .fragmentsAllowed) }
        if page > 1 && metadata == nil { return SearchResults(items: [], hasMore: false, next: nil) }
        let response = try await runtime.decode(SearchResponse.self, "search", [query, metadata])
        let items = response.items.map { tile in
            Manga(sourceId: info.id, id: tile.id, title: tile.title, coverURL: tile.image.flatMap(Self.url), author: tile.subtitle)
        }
        var nextToken: String?
        if let meta = response.metadata, !meta.isNull, let data = try? JSONEncoder().encode(meta) {
            nextToken = String(decoding: data, as: UTF8.self)
        }
        return SearchResults(items: items, hasMore: nextToken != nil && !items.isEmpty, next: nextToken)
    }

    func mangaDetails(_ manga: Manga) async throws -> Manga {
        try await recovering { try await detailsOnce(manga) }
    }

    private func detailsOnce(_ manga: Manga) async throws -> Manga {
        try await waitReady()
        let d = try await runtime.decode(Details.self, "details", [manga.id])
        let detailed = Manga(
            sourceId: info.id, id: manga.id, title: d.title.isEmpty ? manga.title : d.title,
            coverURL: d.image.flatMap(Self.url), author: d.author?.nilIfEmpty, artist: d.artist?.nilIfEmpty,
            summary: d.desc.map(Self.stripHTML), status: PublishingStatus(fuzzy: d.status), tags: d.tags ?? [],
            url: d.url.flatMap(Self.url), isNSFW: d.nsfw ?? false, viewer: d.webtoon == true ? .webtoon : nil)
        return manga.merged(with: detailed)
    }

    func chapters(for manga: Manga) async throws -> [Chapter] {
        try await recovering { try await chaptersOnce(for: manga) }
    }

    private func chaptersOnce(for manga: Manga) async throws -> [Chapter] {
        try await waitReady()
        let list = try await runtime.decode([ChapterDTO].self, "chapters", [manga.id])
        let mapped = list.map { c in
            Chapter(id: c.id, title: c.title?.nilIfEmpty, number: c.number, volume: c.volume,
                    date: c.date.map { Date(timeIntervalSince1970: $0 / 1000) }, scanlator: c.group?.nilIfEmpty,
                    language: c.lang?.nilIfEmpty)
        }
        return Self.newestFirst(mapped)
    }

    /// Paperback sources may return any order; show newest first when every chapter is numbered. Where numbering
    /// starts again in each volume, the volume comes first.
    nonisolated static func newestFirst(_ list: [Chapter]) -> [Chapter] {
        guard list.allSatisfy({ $0.number != nil }) else { return list }
        // One group giving the same number in two volumes, more than once: numbering starts again.
        var volumes: [String: Set<Double>] = [:]
        for chapter in list {
            if let volume = chapter.volume, volume > 0 { volumes["\(chapter.group)|\(chapter.number ?? 0)", default: []].insert(volume) }
        }
        let restarts = volumes.values.filter { $0.count > 1 }.count > 1 && list.allSatisfy { ($0.volume ?? 0) > 0 }
        return list.enumerated().sorted { a, b in
            let l = (a.element.number ?? 0, a.element.volume ?? 0), r = (b.element.number ?? 0, b.element.volume ?? 0)
            if restarts, l.1 != r.1 { return l.1 > r.1 }
            return l != r ? l > r : a.offset < b.offset
        }.map(\.element)
    }

    func pages(for manga: Manga, chapter: Chapter) async throws -> [Page] {
        try await recovering { try await pagesOnce(for: manga, chapter: chapter) }
    }

    private func pagesOnce(for manga: Manga, chapter: Chapter) async throws -> [Page] {
        try await waitReady()
        let dto = try await runtime.decode(PagesDTO.self, "pages", [manga.id, chapter.id])
        if let html = dto.html, dto.pages.isEmpty { return [.text(Self.stripHTML(html))] }
        return dto.pages.compactMap { s in
            if s.hasPrefix("data:"), let comma = s.firstIndex(of: ","), let data = Data(base64Encoded: String(s[s.index(after: comma)...])) {
                return .data(data)
            }
            return Self.url(s).map { .remote($0, headers: [:]) }
        }
    }

    // MARK: Settings

    /// The extension's own settings screen (0.9 `getSettingsForm`, 0.8 `getSourceMenu`). `ref` rebuilds a form
    /// that was returned earlier; `fresh` starts over from the extension.
    func settingsForm(ref: String?, fresh: Bool) async throws -> PaperbackForm {
        try await waitReady()
        return try await runtime.decode(PaperbackForm.self, "settingsForm", [ref, fresh])
    }

    /// Runs a row's callback with its new value (nothing for buttons).
    func settingsAct(_ ref: String, _ value: Any?) async throws {
        try await waitReady()
        _ = try await runtime.invoke("settingsAct", [ref, value])
    }

    func imageHeaders(for url: URL) async -> [String: String] {
        let host = url.host() ?? ""
        if let cached = lock.withLock({ headerCache[host] }) { return cached }
        guard (try? await waitReady()) != nil,
              let headers = try? await runtime.decode([String: String].self, "imageHeaders", [url.absoluteString]) else { return [:] }
        lock.withLock { headerCache[host] = headers }
        return headers
    }

    static func url(_ string: String) -> URL? {
        let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return URL(string: trimmed) ?? URL(string: trimmed.addingPercentEncoding(withAllowedCharacters: .urlFragmentAllowed) ?? "")
    }

    static func stripHTML(_ s: String) -> String {
        s.replacingOccurrences(of: "<br\\s*/?>", with: "\n", options: .regularExpression)
            .replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
            .replacingOccurrences(of: "&quot;", with: "\"").replacingOccurrences(of: "&#39;", with: "'")
            .replacingOccurrences(of: "&lt;", with: "<").replacingOccurrences(of: "&gt;", with: ">")
            // Last, or "&amp;lt;" would turn into a bracket.
            .replacingOccurrences(of: "&amp;", with: "&")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}

/// Arbitrary JSON, used to carry opaque pagination metadata.
enum JSONValue: Codable, Sendable {
    case null, bool(Bool), number(Double), string(String), array([JSONValue]), object([String: JSONValue])

    var isNull: Bool { if case .null = self { return true } else { return false } }

    init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() { self = .null }
        else if let b = try? c.decode(Bool.self) { self = .bool(b) }
        else if let n = try? c.decode(Double.self) { self = .number(n) }
        else if let s = try? c.decode(String.self) { self = .string(s) }
        else if let a = try? c.decode([JSONValue].self) { self = .array(a) }
        else { self = .object(try c.decode([String: JSONValue].self)) }
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .null: try c.encodeNil()
        case .bool(let b): try c.encode(b)
        case .number(let n): try c.encode(n)
        case .string(let s): try c.encode(s)
        case .array(let a): try c.encode(a)
        case .object(let o): try c.encode(o)
        }
    }
}
