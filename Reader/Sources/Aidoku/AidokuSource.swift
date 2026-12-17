import Foundation

/// Adapts an Aidoku `.aix` package (WebAssembly) to `MangaSource`.
final class AidokuSource: MangaSource, @unchecked Sendable {
    let info: SourceInfo
    private let runtime: AidokuRuntime
    private let listings: [String]

    /// Aidoku filter kinds (legacy ABI).
    private enum FilterKind: Int64 { case title = 7, author = 8 }

    init(info: SourceInfo, wasm: [UInt8], sourceJSON: [String: Any]) throws {
        self.info = info
        runtime = try AidokuRuntime(sourceId: info.id, wasm: wasm)
        listings = (sourceJSON["listings"] as? [[String: Any]])?.compactMap { $0["name"] as? String } ?? []
        let exports = runtime.exports
        guard exports.contains("get_manga_list") || exports.contains("get_manga_details") else {
            throw SourceError("This source was built with Aidoku's newer source API, which Reader 0.1 does not run yet.")
        }
    }

    func search(query: String, page: Int, next: String?) async throws -> SearchResults {
        let listing = listings.first
        let result = try await runtime.run { rt -> AidokuRuntime.Value? in
            if query.isEmpty, let listing, rt.exports.contains("get_manga_listing") {
                let rid = rt.store(.object(["name": .string(listing)]))
                return try rt.call("get_manga_listing", [rid, Int32(page)])
            }
            var filters: [AidokuRuntime.Value] = []
            if !query.isEmpty {
                filters.append(.object(["type": .int(FilterKind.title.rawValue), "name": .string("Title"), "value": .string(query)]))
            }
            let rid = rt.store(.array(filters))
            return try rt.call("get_manga_list", [rid, Int32(page)])
        }
        guard let result else { throw SourceError("Source returned no results") }
        let items = (result["manga"]?.array ?? result.array ?? []).compactMap(manga(from:))
        let hasMore = result["hasMore"]?.bool ?? false
        return SearchResults(items: items, hasMore: hasMore, next: nil)
    }

    func mangaDetails(_ manga: Manga) async throws -> Manga {
        let id = manga.id
        let result = try await runtime.run { rt in
            try rt.call("get_manga_details", [rt.store(.object(["id": .string(id)]))])
        }
        guard let result, let detailed = self.manga(from: result) else { return manga }
        var merged = manga.merged(with: detailed)
        merged.id = manga.id
        return merged
    }

    func chapters(for manga: Manga) async throws -> [Chapter] {
        let id = manga.id
        let result = try await runtime.run { rt in
            try rt.call("get_chapter_list", [rt.store(.object(["id": .string(id)]))])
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
        let mangaId = manga.id, chapterId = chapter.id
        let result = try await runtime.run { rt -> AidokuRuntime.Value? in
            let paramCount = rt.exports.contains("get_page_list") ? rt.paramCount("get_page_list") : 1
            if paramCount >= 2 {
                return try rt.call("get_page_list", [rt.store(.string(mangaId)), rt.store(.string(chapterId))])
            }
            let chapterObject = AidokuRuntime.Value.object(["id": .string(chapterId), "mangaId": .string(mangaId)])
            return try rt.call("get_page_list", [rt.store(chapterObject)])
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

extension AidokuRuntime {
    func paramCount(_ export: String) -> Int { exportParamCount[export] ?? 1 }
}
