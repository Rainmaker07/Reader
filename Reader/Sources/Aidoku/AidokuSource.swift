import Foundation

/// Adapts a legacy Aidoku `.aix` package (aidoku-rs 0.2 descriptor ABI) to `MangaSource`.
final class AidokuSource: MangaSource, @unchecked Sendable {
    let info: SourceInfo
    private let runtime: AidokuRuntime
    let settings: SourceSettings?
    private let listingNames: [String]
    private let staticFilters: [SourceFilter]
    private let rawFilters: [String: [String: Any]]

    /// Aidoku filter kinds (legacy ABI).
    private enum FilterKind: Int64 { case text = 2, check = 3, select = 4, sort = 5, title = 7, author = 8, genre = 9 }

    init(info: SourceInfo, wasm: [UInt8], sourceJSON: [String: Any], settingsJSON: Any?, filtersJSON: Any? = nil) throws {
        self.info = info
        AidokuSettings.registerLegacy(sourceId: info.id, sourceJSON: sourceJSON, settingsJSON: settingsJSON)
        runtime = try AidokuRuntime(sourceId: info.id, wasm: wasm)
        listingNames = (sourceJSON["listings"] as? [[String: Any]])?.compactMap { $0["name"] as? String } ?? []
        var raw: [String: [String: Any]] = [:]
        staticFilters = SourceFilter.parseLegacy(filtersJSON, raw: &raw)
        rawFilters = raw
        let items = AidokuSettings.legacyItems(sourceJSON: sourceJSON, settingsJSON: settingsJSON)
        settings = items.isEmpty ? nil : SourceSettings(items: items, store: AidokuLegacyStore(sourceId: info.id))
        let exports = runtime.exports
        guard exports.contains("get_manga_list") || exports.contains("get_manga_details") else {
            throw SourceError("Not a legacy Aidoku source")
        }
    }

    func listings() async -> [SourceListing] {
        listingNames.map { SourceListing(id: $0, name: $0) }
    }

    func listing(_ listing: SourceListing, page: Int) async throws -> SearchResults {
        let name = listing.name
        let result = try await runtime.run { rt -> AidokuRuntime.Value? in
            let rid = rt.store(.object(["name": .string(name), "flags": .int(0)]))
            return try rt.call("get_manga_listing", [rid, Int32(page)])
        }
        return try searchResults(result)
    }

    func filters() async -> [SourceFilter] { staticFilters }

    func search(query: String, page: Int, next: String?) async throws -> SearchResults {
        try await search(query: query, page: page, next: next, filters: FilterSelection())
    }

    func search(query: String, page: Int, next: String?, filters: FilterSelection) async throws -> SearchResults {
        if query.isEmpty, filters.isEmpty, runtime.exports.contains("get_manga_listing"), let first = listingNames.first {
            return try await listing(SourceListing(id: first, name: first), page: page)
        }
        var encoded: [AidokuRuntime.Value] = []
        if !query.isEmpty {
            encoded.append(.object(["type": .int(FilterKind.title.rawValue), "name": .string("Title"), "value": .string(query)]))
        }
        for (filter, value) in filters.effective(for: staticFilters) {
            if let object = legacyObject(filter, value) { encoded.append(object) }
        }
        let list = encoded
        let result = try await runtime.run { rt -> AidokuRuntime.Value? in
            let rid = rt.store(.array(list))
            return try rt.call("get_manga_list", [rid, Int32(page)])
        }
        return try searchResults(result)
    }

    private func searchResults(_ result: AidokuRuntime.Value?) throws -> SearchResults {
        guard let result else { throw SourceError("Source returned no results") }
        let items = (result["manga"]?.array ?? result.array ?? []).compactMap(manga(from:))
        return SearchResults(items: items, hasMore: result["hasMore"]?.bool ?? false, next: nil)
    }

    /// The `{ type, name, value, … }` object a legacy source reads for one filter.
    private func legacyObject(_ filter: SourceFilter, _ value: FilterValue) -> AidokuRuntime.Value? {
        let raw = rawFilters[filter.id] ?? [:]
        let parts = (filter.id.split(separator: "/").last ?? "").split(separator: ":", maxSplits: 2, omittingEmptySubsequences: false)
        let typeName = parts.count > 1 ? String(parts[1]) : ""
        let name = raw["name"] as? String ?? (parts.count > 2 ? String(parts[2]) : "")
        var fields: [String: AidokuRuntime.Value] = ["name": .string(name)]
        if let id = raw["id"] { fields["id"] = .string("\(id)") }
        switch (typeName, value) {
        case ("title", .text(let text)): fields["type"] = .int(FilterKind.title.rawValue); fields["value"] = .string(text)
        case ("author", .text(let text)): fields["type"] = .int(FilterKind.author.rawValue); fields["value"] = .string(text)
        case ("text", .text(let text)): fields["type"] = .int(FilterKind.text.rawValue); fields["value"] = .string(text)
        case ("check", .check(let state)): fields["type"] = .int(FilterKind.check.rawValue); fields["value"] = .bool(state == 1)
        case ("genre", .check(let state)): fields["type"] = .int(FilterKind.genre.rawValue); fields["value"] = .bool(state == 1)
        case ("select", .select(let index)):
            fields["type"] = .int(FilterKind.select.rawValue)
            fields["value"] = .int(Int64(index) ?? 0)
        case ("sort", .sort(let index, let ascending)):
            fields["type"] = .int(FilterKind.sort.rawValue)
            fields["value"] = .object(["index": .int(Int64(index)), "ascending": .bool(ascending)])
        default: return nil
        }
        return .object(fields)
    }

    func mangaDetails(_ manga: Manga) async throws -> Manga {
        let object = Self.object(for: manga)
        let result = try await runtime.run { rt in
            try rt.call("get_manga_details", [rt.store(object)])
        }
        guard let result, let detailed = self.manga(from: result) else { return manga }
        var merged = manga.merged(with: detailed)
        merged.id = manga.id
        return merged
    }

    func chapters(for manga: Manga) async throws -> [Chapter] {
        let object = Self.object(for: manga)
        let result = try await runtime.run { rt in
            try rt.call("get_chapter_list", [rt.store(object)])
        }
        return (result?.array ?? []).compactMap { c -> Chapter? in
            guard let cid = c["id"]?.string, !cid.isEmpty else { return nil }
            let number = c["chapter"]?.double.flatMap { $0 >= 0 ? $0 : nil }
            let volume = c["volume"]?.double.flatMap { $0 > 0 ? $0 : nil }
            let date = c["dateUpdated"]?.double.flatMap { $0 > 0 ? Date(timeIntervalSince1970: $0) : nil }
            return Chapter(id: cid, title: c["title"]?.string?.nilIfEmpty, number: number, volume: volume, date: date,
                           scanlator: c["scanlator"]?.string?.nilIfEmpty, language: c["lang"]?.string?.nilIfEmpty,
                           url: c["url"]?.string.flatMap(URL.init(string:)))
        }
    }

    func pages(for manga: Manga, chapter: Chapter) async throws -> [Page] {
        // Same keys Aidoku exposes for a chapter object.
        var fields: [String: AidokuRuntime.Value] = ["id": .string(chapter.id), "mangaId": .string(manga.id)]
        if let title = chapter.title { fields["title"] = .string(title) }
        if let scanlator = chapter.scanlator { fields["scanlator"] = .string(scanlator) }
        if let number = chapter.number { fields["chapterNum"] = .float(number) }
        if let volume = chapter.volume { fields["volumeNum"] = .float(volume) }
        let chapterObject = AidokuRuntime.Value.object(fields)
        let result = try await runtime.run { rt -> AidokuRuntime.Value? in
            try rt.call("get_page_list", [rt.store(chapterObject)])
        }
        let pages = (result?.array ?? []).sorted { ($0["index"]?.int ?? 0) < ($1["index"]?.int ?? 0) }
        return pages.compactMap { p -> Page? in
            if let s = p["url"]?.string, !s.isEmpty, let url = URL(string: s) { return .remote(url, headers: [:]) }
            if let b64 = p["base64"]?.string, !b64.isEmpty, let data = Data(base64Encoded: b64) { return .data(data) }
            if let text = p["text"]?.string, !text.isEmpty { return .text(text) }
            return nil
        }
    }

    func imageHeaders(for url: URL) async -> [String: String] {
        guard runtime.exports.contains("modify_image_request") else { return [:] }
        let headers = try? await runtime.run { rt -> [String: String] in
            let request = AidokuRuntime.NetRequest(method: "GET")
            request.url = url.absoluteString
            let rid = rt.store(.request(request))
            _ = try rt.call("modify_image_request", [rid])
            return request.headers
        }
        return headers ?? [:]
    }

    /// Same keys Aidoku exposes for a manga object.
    static func object(for manga: Manga) -> AidokuRuntime.Value {
        var fields: [String: AidokuRuntime.Value] = [
            "id": .string(manga.id), "title": .string(manga.title),
            "tags": .array(manga.tags.map { .string($0) }),
            "status": .int(Int64(legacyStatus(manga.status))), "nsfw": .int(manga.isNSFW ? 2 : 0),
            "viewer": .int(Int64(legacyViewer(manga.viewer))),
        ]
        if let author = manga.author { fields["author"] = .string(author) }
        if let artist = manga.artist { fields["artist"] = .string(artist) }
        if let summary = manga.summary { fields["description"] = .string(summary) }
        if let cover = manga.coverURL { fields["cover"] = .string(cover.absoluteString) }
        if let url = manga.url { fields["url"] = .string(url.absoluteString) }
        return .object(fields)
    }

    private static func legacyStatus(_ s: PublishingStatus) -> Int {
        switch s {
        case .unknown: 0
        case .ongoing: 1
        case .completed: 2
        case .cancelled: 3
        case .hiatus: 4
        }
    }

    private static func legacyViewer(_ v: ReadingMode?) -> Int {
        switch v {
        case .rightToLeft?: 1
        case .leftToRight?: 2
        case .vertical?: 3
        case .webtoon?: 4
        case nil: 0
        }
    }

    private func manga(from v: AidokuRuntime.Value) -> Manga? {
        guard let id = v["id"]?.string, !id.isEmpty else { return nil }
        let status: PublishingStatus = switch v["status"]?.int ?? 0 {
        case 1: .ongoing
        case 2: .completed
        case 3: .cancelled
        case 4: .hiatus
        default: .unknown
        }
        let viewer: ReadingMode? = switch v["viewer"]?.int ?? 0 {
        case 1: .rightToLeft
        case 2: .leftToRight
        case 3: .vertical
        case 4: .webtoon
        default: nil
        }
        return Manga(
            sourceId: info.id, id: id, title: v["title"]?.string ?? id,
            coverURL: v["cover"]?.string.flatMap { $0.isEmpty ? nil : URL(string: $0) },
            author: v["author"]?.string?.nilIfEmpty, artist: v["artist"]?.string?.nilIfEmpty,
            summary: v["description"]?.string?.nilIfEmpty, status: status,
            tags: v["tags"]?.array?.compactMap(\.string) ?? [],
            url: v["url"]?.string.flatMap(URL.init(string:)),
            isNSFW: (v["nsfw"]?.int ?? 0) >= 2, viewer: viewer)
    }
}
