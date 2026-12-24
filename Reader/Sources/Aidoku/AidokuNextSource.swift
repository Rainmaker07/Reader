import CoreGraphics
import Foundation

/// Adapts an Aidoku source built with the 2025 `aidoku-rs` API to `MangaSource`.
final class AidokuNextSource: MangaSource, @unchecked Sendable {
    let info: SourceInfo
    let settings: SourceSettings?
    private let runtime: AidokuNextRuntime
    private let staticListings: [AidokuNext.Listing]
    private let staticFilters: [SourceFilter]
    private let customImages: Bool
    private let lock = NSLock()
    private var cachedListings: [SourceListing]?
    private var cachedFilters: [SourceFilter]?

    init(info: SourceInfo, wasm: [UInt8], sourceJSON: [String: Any], settingsJSON: Any?, filtersJSON: Any? = nil) throws {
        self.info = info
        AidokuSettings.registerNext(sourceId: info.id, sourceJSON: sourceJSON, settingsJSON: settingsJSON)
        runtime = try AidokuNextRuntime(sourceId: info.id, wasm: wasm)
        staticListings = (sourceJSON["listings"] as? [[String: Any]] ?? []).compactMap { item in
            guard let name = item["name"] as? String else { return nil }
            let kind: UInt32 = (item["kind"] as? Int) == 1 || (item["kind"] as? String)?.lowercased() == "list" ? 1 : 0
            return AidokuNext.Listing(id: item["id"] as? String ?? name, name: name, kind: kind)
        }
        staticFilters = SourceFilter.parse(filtersJSON)
        let exports = runtime.exports
        customImages = exports.contains("get_image_request") || exports.contains("process_page_image")
        guard exports.contains("get_search_manga_list") || exports.contains("get_manga_update") else {
            throw SourceError("Unsupported Aidoku source format")
        }
        let items = AidokuSettings.nextItems(sourceJSON: sourceJSON, settingsJSON: settingsJSON)
        let runtime = self.runtime
        settings = items.isEmpty ? nil : SourceSettings(items: items, store: AidokuNextStore(sourceId: info.id, notify: { name in
            guard runtime.exports.contains("handle_notification") else { return }
            Task {
                _ = try? await runtime.run { rt in
                    let rid = rt.store { $0.string(name) }
                    defer { rt.destroy(rid) }
                    _ = try rt.engine.call("handle_notification", [.i32(rid)])
                }
            }
        }))
    }

    var supportsHome: Bool { runtime.exports.contains("get_home") }

    // MARK: Listings & filters

    func listings() async -> [SourceListing] {
        if let cached = lock.withLock({ cachedListings }) { return cached }
        let exports = runtime.exports
        var list = staticListings
        if list.isEmpty, exports.contains("get_listings") {
            let dynamic = try? await runtime.run { rt -> [AidokuNext.Listing] in
                let raw = try rt.callForResult("get_listings", [])
                var r = PostcardReader(raw)
                return try r.seq { try AidokuNext.Listing.decode(&$0) }
            }
            // Not remembered when it failed (offline, for example), so the next visit asks again.
            guard let dynamic else { return [] }
            list = dynamic
        }
        let mapped = list.map { SourceListing(id: $0.id, name: $0.name, isList: $0.kind == 1) }
        lock.withLock { cachedListings = mapped }
        return mapped
    }

    func listing(_ listing: SourceListing, page: Int) async throws -> SearchResults {
        let encoded = AidokuNext.Listing(id: listing.id, name: listing.name, kind: listing.isList ? 1 : 0)
        let data = try await runtime.run { rt -> Data in
            let rid = rt.store { encoded.encode(&$0) }
            defer { rt.destroy(rid) }
            return try rt.callForResult("get_manga_list", [rid, Int32(page)])
        }
        var reader = PostcardReader(data)
        let result = try AidokuNext.MangaPageResult.decode(&reader)
        return SearchResults(items: result.entries.map(map), hasMore: result.hasNextPage, next: nil)
    }

    func filters() async -> [SourceFilter] {
        if let cached = lock.withLock({ cachedFilters }) { return cached }
        var all = staticFilters
        if runtime.exports.contains("get_filters") {
            let dynamic = try? await runtime.run { rt -> [SourceFilter] in
                let raw = try rt.callForResult("get_filters", [])
                var r = PostcardReader(raw)
                return try r.seq { try AidokuNext.decodeFilter(&$0) }
            }
            guard let dynamic else { return all }
            all += dynamic
        }
        lock.withLock { cachedFilters = all }
        return all
    }

    // MARK: Home

    func home() async throws -> SourceHome? {
        guard runtime.exports.contains("get_home") else { return nil }
        let mapping = AidokuNext.HomeMapping(manga: { [self] in map($0) }, chapter: { Self.mapChapter($0) })
        let (final, partials) = try await runtime.run { rt -> (Data, [Data]) in
            let data = try rt.callForResult("get_home", [])
            return (data, rt.partials)
        }
        // Sources may send the layout first and then fill each row as it loads; the returned layout wins when present.
        var slots: [HomeComponent] = []
        for data in partials {
            switch AidokuNext.decodeHomePartial(data, mapping) {
            case .layout(let layout)?: slots = layout
            case .component(let component)?:
                if let index = slots.firstIndex(where: { $0.isPlaceholder && $0.title == component.title })
                    ?? slots.firstIndex(where: { $0.isPlaceholder }) {
                    slots[index] = component
                } else {
                    slots.append(component)
                }
            case nil: break
            }
        }
        var reader = PostcardReader(final)
        if let components = try? AidokuNext.decodeHomeLayout(&reader, mapping), components.contains(where: { !$0.isPlaceholder }) {
            slots = components
        }
        var components = slots.filter { !$0.isPlaceholder }
        for index in components.indices { components[index].id = index }
        return SourceHome(components: components)
    }

    // MARK: Search

    func search(query: String, page: Int, next: String?) async throws -> SearchResults {
        try await search(query: query, page: page, next: next, filters: FilterSelection())
    }

    func search(query: String, page: Int, next: String?, filters: FilterSelection) async throws -> SearchResults {
        let exports = runtime.exports
        // No query and no filters: show the first listing, as the Aidoku app does.
        if query.isEmpty, filters.isEmpty, exports.contains("get_manga_list"), let first = await listings().first {
            return try await listing(first, page: page)
        }
        let values = filters.effective(for: await self.filters())
        let encodedValues = AidokuNext.encodeFilterValues(values)
        let data = try await runtime.run { rt -> Data in
            let queryRid: Int32 = query.isEmpty ? -1 : rt.store(.buffer(Data(query.utf8)))
            let filtersRid = rt.store(.buffer(encodedValues))
            defer {
                rt.destroy(queryRid)
                rt.destroy(filtersRid)
            }
            return try rt.callForResult("get_search_manga_list", [queryRid, Int32(page), filtersRid])
        }
        var reader = PostcardReader(data)
        let result = try AidokuNext.MangaPageResult.decode(&reader)
        return SearchResults(items: result.entries.map(map), hasMore: result.hasNextPage, next: nil)
    }

    // MARK: Details & chapters

    func mangaDetails(_ manga: Manga) async throws -> Manga {
        merge(try await update(manga, details: true, chapters: false), into: manga)
    }

    /// The source runs one call at a time, so asking twice would load the title's page twice, one after the other.
    func detailsAndChapters(for manga: Manga) async throws -> (details: Manga, chapters: [Chapter])? {
        let updated = try await update(manga, details: true, chapters: true)
        return (merge(updated, into: manga), (updated.chapters ?? []).map(Self.mapChapter))
    }

    private func merge(_ updated: AidokuNext.Manga, into manga: Manga) -> Manga {
        var merged = manga.merged(with: map(updated))
        merged.id = manga.id
        return merged
    }

    func chapters(for manga: Manga) async throws -> [Chapter] {
        let updated = try await update(manga, details: false, chapters: true)
        return (updated.chapters ?? []).map(Self.mapChapter)
    }

    static func mapChapter(_ c: AidokuNext.Chapter) -> AppChapter {
        AppChapter(
            id: c.key,
            title: c.title?.nilIfEmpty,
            number: c.chapterNumber.map(Double.init),
            volume: c.volumeNumber.map(Double.init),
            date: c.dateUploaded.map { Date(timeIntervalSince1970: TimeInterval($0)) },
            scanlator: c.scanlators?.joined(separator: ", ").nilIfEmpty,
            language: c.language,
            url: c.url.flatMap(URL.init(string:)),
            payload: c.locked ? "locked" : nil)
    }

    private func update(_ manga: Manga, details: Bool, chapters: Bool) async throws -> AidokuNext.Manga {
        let encoded = encode(manga)
        let data = try await runtime.run { rt -> Data in
            let rid = rt.store { encoded.encode(&$0) }
            defer { rt.destroy(rid) }
            return try rt.callForResult("get_manga_update", [rid, details ? 1 : 0, chapters ? 1 : 0])
        }
        var reader = PostcardReader(data)
        return try AidokuNext.Manga.decode(&reader)
    }

    // MARK: Pages

    func pages(for manga: Manga, chapter: Chapter) async throws -> [Page] {
        let encodedManga = encode(manga)
        let encodedChapter = AidokuNext.Chapter(
            key: chapter.id, title: chapter.title, chapterNumber: chapter.number.map(Float.init),
            volumeNumber: chapter.volume.map(Float.init), dateUploaded: chapter.date.map { $0.timeIntervalSince1970.clampedInt64 },
            scanlators: chapter.scanlator.map { [$0] }, url: chapter.url?.absoluteString, language: chapter.language,
            thumbnail: nil, locked: chapter.payload == "locked")
        let sourceId = info.id
        let customImages = customImages
        return try await runtime.run { rt -> [Page] in
            let mangaRid = rt.store { encodedManga.encode(&$0) }
            let chapterRid = rt.store { encodedChapter.encode(&$0) }
            defer {
                rt.destroy(mangaRid)
                rt.destroy(chapterRid)
            }
            let data = try rt.callForResult("get_page_list", [mangaRid, chapterRid])
            var reader = PostcardReader(data)
            let pages = try reader.seq { try AidokuNext.Page.decode(&$0) }
            return pages.compactMap { page -> Page? in
                switch page.content {
                case .url(let string, let context):
                    guard let url = URL(string: string) else { return nil }
                    if customImages { return .sourceImage(url, sourceId: sourceId, context: context) }
                    return .remote(url, headers: [:])
                case .text(let text):
                    return .text(text)
                case .image(let rid):
                    defer { rt.destroy(rid) }
                    return rt.image(rid).flatMap(AidokuNextRuntime.pageData).map { .data($0) }
                case .zip(let url, let path):
                    return URL(string: url).map { .remoteArchiveEntry($0, entry: path) }
                }
            }
        }
    }

    // MARK: Images

    func imageHeaders(for url: URL) async -> [String: String] {
        guard runtime.exports.contains("get_image_request") else { return [:] }
        let headers = try? await runtime.run { rt -> [String: String] in
            guard let request = try Self.imageRequest(rt, url: url, context: nil) else { return [:] }
            defer { rt.destroy(request) }
            return rt.request(request)?.headers ?? [:]
        }
        return headers ?? [:]
    }

    /// Fetches a page through the source: `get_image_request` builds the request and
    /// `process_page_image` can rewrite the image (e.g. to unscramble tiles).
    func loadImage(url: URL, context: [String: String]?) async throws -> Data? {
        // The source's code runs one call at a time, so only building the request and processing the picture happen
        // there. The download itself runs outside it; otherwise pages would load strictly one after another.
        let (requestRid, request, interval) = try await runtime.run { rt -> (Int32, AidokuNextRuntime.Request, TimeInterval?) in
            if let rid = try Self.imageRequest(rt, url: url, context: context), let request = rt.request(rid) {
                return (rid, request, rt.rateInterval)
            }
            let request = AidokuNextRuntime.Request()
            request.url = url.absoluteString
            return (rt.store(.request(request)), request, rt.rateInterval)
        }
        let result: Result<Data, Error>
        do {
            result = .success(try await finishImage(request, context: context, interval: interval))
        } catch {
            result = .failure(error)
        }
        _ = try? await runtime.run { $0.destroy(requestRid) }
        return try result.get()
    }

    private func finishImage(_ request: AidokuNextRuntime.Request, context: [String: String]?, interval: TimeInterval?) async throws -> Data {
        if request.response == nil {
            await AidokuNextRuntime.fetch(request, minInterval: interval, sourceId: info.id, image: interval == nil)
        }
        guard let response = request.response else { throw SourceError("Image request failed") }
        guard runtime.exports.contains("process_page_image"), let image = AidokuNextRuntime.cgImage(response.data) else {
            guard (200..<400).contains(response.status) else { throw SourceError("Image HTTP \(response.status)") }
            return response.data
        }
        let processed = try await runtime.run { rt -> CGImage? in
            let imageRid = rt.store(.image(image))
            let responseRid = rt.store { w in
                w.u32(UInt32(max(0, response.status)))
                w.stringMap(response.headers)
                w.option(request.url) { $0.string($1) }
                w.stringMap(request.headers)
                w.i32(imageRid)
            }
            let contextRid: Int32 = context.map { ctx in rt.store { $0.stringMap(ctx) } } ?? -1
            defer {
                rt.destroy(imageRid)
                rt.destroy(responseRid)
                rt.destroy(contextRid)
            }
            let result = try rt.callForResult("process_page_image", [responseRid, contextRid])
            let outputRid = try rt.decodeInt32(result)
            defer { if outputRid != imageRid { rt.destroy(outputRid) } }
            return rt.image(outputRid)
        }
        return processed.flatMap(AidokuNextRuntime.pageData) ?? response.data
    }

    private static func imageRequest(_ rt: AidokuNextRuntime, url: URL, context: [String: String]?) throws -> Int32? {
        guard rt.exports.contains("get_image_request") else { return nil }
        let urlRid = rt.store { $0.string(url.absoluteString) }
        let contextRid: Int32 = context.map { ctx in rt.store { $0.stringMap(ctx) } } ?? -1
        defer {
            rt.destroy(urlRid)
            rt.destroy(contextRid)
        }
        let result = try rt.callForResult("get_image_request", [urlRid, contextRid])
        return try rt.decodeInt32(result)
    }

    // MARK: Mapping

    private func encode(_ manga: Manga) -> AidokuNext.Manga {
        let status: UInt32
        switch manga.status {
        case .unknown: status = 0
        case .ongoing: status = 1
        case .completed: status = 2
        case .cancelled: status = 3
        case .hiatus: status = 4
        }
        let viewer: UInt32
        switch manga.viewer {
        case .leftToRight?: viewer = 1
        case .rightToLeft?: viewer = 2
        case .vertical?: viewer = 3
        case .webtoon?: viewer = 4
        case nil: viewer = 0
        }
        return AidokuNext.Manga(
            key: manga.id, title: manga.title, cover: manga.coverURL?.absoluteString,
            artists: manga.artist.map { [$0] }, authors: manga.author.map { [$0] }, description: manga.summary,
            url: manga.url?.absoluteString, tags: manga.tags.isEmpty ? nil : manga.tags,
            status: status, contentRating: manga.isNSFW ? 3 : 0, viewer: viewer)
    }

    private func map(_ m: AidokuNext.Manga) -> Manga {
        Manga(
            sourceId: info.id, id: m.key, title: m.title.isEmpty ? m.key : m.title,
            coverURL: m.cover.flatMap { $0.isEmpty ? nil : URL(string: $0) },
            author: m.authors?.joined(separator: ", ").nilIfEmpty,
            artist: m.artists?.joined(separator: ", ").nilIfEmpty,
            summary: m.description?.nilIfEmpty,
            status: Self.statuses[m.status] ?? .unknown,
            tags: m.tags ?? [],
            url: m.url.flatMap(URL.init(string:)),
            isNSFW: m.contentRating == 3,
            viewer: Self.viewers[m.viewer])
    }

    private static let statuses: [UInt32: PublishingStatus] = [0: .unknown, 1: .ongoing, 2: .completed, 3: .cancelled, 4: .hiatus]
    private static let viewers: [UInt32: ReadingMode] = [1: .leftToRight, 2: .rightToLeft, 3: .vertical, 4: .webtoon]
}
