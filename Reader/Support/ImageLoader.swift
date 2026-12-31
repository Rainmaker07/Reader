import CryptoKit
import Foundation
import ImageIO
import PDFKit
import UIKit

/// Loads and decodes page images and covers from any origin, with an in-memory cache.
actor ImageLoader {
    static let shared = ImageLoader()

    /// Decoded images. NSCache is thread-safe, so views can peek at it without waiting for the actor.
    nonisolated(unsafe) private let cache: NSCache<NSString, UIImage> = {
        let c = NSCache<NSString, UIImage>()
        c.totalCostLimit = 256 << 20
        return c
    }()
    private var archives: [URL: (changed: Date?, archive: ZipArchive)] = [:]
    private let decoding = Flights<UIImage>()
    private let downloading = Flights<Data>()
    private var archiveDownloads: [URL: Task<URL, Error>] = [:]
    private var prefetchTask: Task<Void, Never>?
    private var warmTask: Task<Void, Never>?

    /// Downloaded but not yet decoded pages (compressed, so many fit). Lets the reader fetch far ahead cheaply.
    nonisolated(unsafe) private static let dataCache: NSCache<NSString, NSData> = {
        let c = NSCache<NSString, NSData>()
        c.totalCostLimit = 96 << 20
        return c
    }()

    /// The size reader pages are decoded at.
    static let pageDimension: CGFloat = 2400

    /// Width ÷ height of pages seen so far. The reader keeps a page's space with it while its picture isn't in memory.
    nonisolated(unsafe) private static let ratios: NSCache<NSString, NSNumber> = {
        let c = NSCache<NSString, NSNumber>()
        c.countLimit = 4000
        return c
    }()

    nonisolated static func aspectRatio(of page: Page) -> CGFloat? {
        ratios.object(forKey: cacheKey(page) as NSString).map { CGFloat($0.doubleValue) }
    }

    /// The same picture is shown small in lists and large elsewhere, so the size is part of the key.
    private static func imageKey(_ page: Page, _ maxDimension: CGFloat) -> String { "\(Int(maxDimension))|\(cacheKey(page))" }

    /// A decoded page that is already in memory, if any.
    nonisolated func cachedImage(for page: Page, cropped: Bool = false) -> UIImage? {
        cache.object(forKey: (cropped ? Self.croppedKey(page) : Self.imageKey(page, Self.pageDimension)) as NSString)
    }

    private static func croppedKey(_ page: Page) -> String { "crop|\(cacheKey(page))" }

    /// A page without its empty margin.
    func croppedImage(for page: Page, headers: [String: String] = [:]) async throws -> UIImage {
        let key = Self.croppedKey(page) as NSString
        if let cached = cache.object(forKey: key) { return cached }
        let whole = try await image(for: page, headers: headers)
        if let cached = cache.object(forKey: key) { return cached }
        let image = await Task.detached(priority: .userInitiated) { BorderCrop.cropped(whole) }.value
        cache.setObject(image, forKey: key, cost: Self.cost(of: whole))
        // Both share their pixels, which would otherwise be counted twice.
        cache.removeObject(forKey: Self.imageKey(page, Self.pageDimension) as NSString)
        return image
    }

    private static func isRemote(_ page: Page) -> Bool {
        switch page {
        case .remote, .sourceImage, .remoteArchiveEntry: true
        default: false
        }
    }

    /// Warms the pages after the one being read: the first few are decoded, the rest are only downloaded.
    /// A few requests run at a time at low priority so reading stays smooth, and a newer call replaces an older one.
    func prefetch(_ pages: [Page], headers: [String: String], cropped: Bool = false, decodeAhead: Int = 3) {
        prefetchTask?.cancel()
        let low = ProcessInfo.processInfo.isLowPowerModeEnabled
        let list = pages.prefix(low ? 4 : 10)
        let concurrency = low ? 1 : 3
        let decode = low ? 1 : decodeAhead
        // Pages on the device only need decoding; there is nothing to download further ahead.
        guard list.enumerated().contains(where: { $0 < decode || Self.isRemote($1) }) else { return }
        prefetchTask = Task(priority: .utility) {
            await withTaskGroup(of: Void.self) { group in
                group.addTask {
                    var decoded = 0
                    for page in list.prefix(decode) {
                        // A few long webtoon strips would push each other out of the cache.
                        if Task.isCancelled || decoded >= Self.decodeAheadBytes { return }
                        let image = cropped ? try? await self.croppedImage(for: page, headers: headers)
                            : try? await self.image(for: page, headers: headers)
                        if let image { decoded += Self.cost(of: image) }
                    }
                }
                var running = 0
                for page in list where Self.isRemote(page) {
                    if Task.isCancelled { break }
                    if running >= concurrency { await group.next(); running -= 1 }
                    group.addTask { _ = try? await self.fetchData(page, headers: headers) }
                    running += 1
                }
                await group.waitForAll()
            }
        }
    }

    private static let decodeAheadBytes = 80 << 20

    private static func cost(of image: UIImage) -> Int { Int(image.size.width * image.size.height * image.scale * image.scale * 4) }

    /// Downloads the first pages of the next chapter ahead of time (bytes only, no decoding).
    func warm(_ pages: [Page], headers: [String: String]) {
        warmTask?.cancel()
        let list = pages.filter(Self.isRemote).prefix(3)
        guard !list.isEmpty, !ProcessInfo.processInfo.isLowPowerModeEnabled else { return }
        warmTask = Task(priority: .utility) {
            for page in list {
                if Task.isCancelled { return }
                _ = try? await self.fetchData(page, headers: headers)
            }
        }
    }

    func cancelPrefetch() {
        prefetchTask?.cancel()
        warmTask?.cancel()
        PDFPages.close()
        prefetchTask = nil
        warmTask = nil
    }

    func image(for page: Page, headers: [String: String] = [:], maxDimension: CGFloat = ImageLoader.pageDimension) async throws -> UIImage {
        let key = Self.imageKey(page, maxDimension) as NSString
        if let cached = cache.object(forKey: key) { return cached }
        let image = try await decoding.value(for: key as String) {
            try await self.load(page, headers: headers, maxDimension: maxDimension)
        }
        if image.size.width > 0, image.size.height > 0 {
            Self.ratios.setObject(NSNumber(value: Double(image.size.width / image.size.height)), forKey: Self.cacheKey(page) as NSString)
        }
        cache.setObject(image, forKey: key, cost: Self.cost(of: image))
        return image
    }

    private func load(_ page: Page, headers: [String: String], maxDimension: CGFloat) async throws -> UIImage {
        switch page {
        case .remote, .sourceImage, .remoteArchiveEntry:
            let data = try await fetchData(page, headers: headers)
            return try await Task.detached(priority: .userInitiated) { try Self.decode(data, maxDimension: maxDimension) }.value
        case .archiveEntry(let archiveURL, let path):
            let archive = try self.archive(at: archiveURL)
            guard let entry = archive.entry(named: path) else { throw SourceError("Missing page") }
            // Unpacking happens off the actor, so one big page doesn't hold up every other image.
            return try await Task.detached(priority: .userInitiated) {
                try Self.decode(try archive.extract(entry), maxDimension: maxDimension)
            }.value
        default:
            return try await Task.detached(priority: .userInitiated) { try Self.decodeLocal(page, maxDimension: maxDimension) }.value
        }
    }

    /// The size of the tiles a favorite's cover is picked from.
    private static let tile = CGSize(width: 300, height: 450)

    /// A whole page, small enough to cut tiles from. Pages of a webtoon are long strips with many panels, which take
    /// around 100 MB each at reading size: a grid of those would fill the memory.
    func strip(for page: Page, headers: [String: String] = [:]) async throws -> UIImage {
        let key = Self.stripKey(page)
        if let cached = cache.object(forKey: key) { return cached }
        // All tiles of a page ask at the same time.
        let strip = try await decoding.value(for: key as String) {
            try await self.loadStrip(page, headers: headers)
        }
        cache.setObject(strip, forKey: key, cost: Self.cost(of: strip))
        return strip
    }

    private func loadStrip(_ page: Page, headers: [String: String]) async throws -> UIImage {
        switch page {
        case .pdf, .text: return try await image(for: page, maxDimension: Self.tile.height)
        default: return try await StripDecoder.shared.decode(try await fetchData(page, headers: headers))
        }
    }

    nonisolated func cachedStrip(for page: Page) -> UIImage? { cache.object(forKey: Self.stripKey(page)) }

    private static func stripKey(_ page: Page) -> NSString { "strip|\(cacheKey(page))" as NSString }

    /// One at a time: the pictures are large while they are being made smaller.
    private actor StripDecoder {
        static let shared = StripDecoder()
        func decode(_ data: Data) throws -> UIImage { try ImageLoader.decodeStrip(data) }
    }

    /// As wide as a tile, however long that makes it. Only extremely long ones get narrower than that.
    nonisolated static func decodeStrip(_ data: Data) throws -> UIImage {
        try decode(data) { width, height in
            guard width > 0, height > 0 else { return tile.height }
            let scale = min(1, max(tile.width / width, tile.height / height))
            return min(max(width, height) * scale, 16_000)
        }
    }

    /// The original bytes of a page, before decoding. Used for display and for saving downloads.
    func fetchData(_ page: Page, headers: [String: String] = [:]) async throws -> Data {
        guard Self.isRemote(page) else { return try await fetchDataUncached(page, headers: headers) }
        let key = Self.cacheKey(page)
        if let hit = Self.dataCache.object(forKey: key as NSString) { return hit as Data }
        let data = try await downloading.value(for: key) { try await self.fetchDataUncached(page, headers: headers) }
        Self.dataCache.setObject(data as NSData, forKey: key as NSString, cost: data.count)
        return data
    }

    private func fetchDataUncached(_ page: Page, headers: [String: String]) async throws -> Data {
        switch page {
        case .remote(let url, let pageHeaders):
            var request = URLRequest(url: url)
            headers.merging(pageHeaders) { $1 }.forEach { request.setValue($1, forHTTPHeaderField: $0) }
            let response = try await HTTP.send(request, image: true)
            guard (200..<400).contains(response.status) else { throw SourceError("Image HTTP \(response.status)") }
            return response.data
        case .sourceImage(let url, let sourceId, let context):
            let source = await SourceManager.shared.loadedSource(id: sourceId)
            var data = try await source?.loadImage(url: url, context: context)
            if data == nil {
                var request = URLRequest(url: url)
                let extra = await source?.imageHeaders(for: url) ?? [:]
                headers.merging(extra) { $1 }.forEach { request.setValue($1, forHTTPHeaderField: $0) }
                let response = try await HTTP.send(request, image: true)
                guard (200..<400).contains(response.status) else { throw SourceError("Image HTTP \(response.status)") }
                data = response.data
            }
            guard let data else { throw SourceError("Image unavailable") }
            return data
        case .remoteArchiveEntry(let url, let path):
            let local = try await downloadedArchive(url)
            let archive = try self.archive(at: local)
            guard let entry = archive.entry(named: path) else { throw SourceError("Missing page") }
            return try archive.extract(entry)
        case .data(let data):
            return data
        case .file(let url):
            return try FileVault.read(url)
        case .archiveEntry(let archiveURL, let path):
            let archive = try self.archive(at: archiveURL)
            guard let entry = archive.entry(named: path) else { throw SourceError("Missing page") }
            return try archive.extract(entry)
        case .pdf, .text:
            throw SourceError("This page can't be saved as an image")
        }
    }

    private static let archiveFolder = URL.cachesDirectory.appending(path: "Archives", directoryHint: .isDirectory)

    /// The local copy of a remote ZIP. Pages asked for at the same time share one download.
    private func downloadedArchive(_ url: URL) async throws -> URL {
        let name = Data(url.absoluteString.utf8).shortHash(16)
        let local = Self.archiveFolder.appending(path: "\(name).zip")
        if FileManager.default.fileExists(atPath: local.path(percentEncoded: false)) { return local }
        if let running = archiveDownloads[url] { return try await running.value }
        let task = Task<URL, Error> {
            let response = try await HTTP.send(URLRequest(url: url))
            guard (200..<300).contains(response.status) else { throw SourceError("Archive HTTP \(response.status)") }
            try FileManager.default.createDirectory(at: Self.archiveFolder, withIntermediateDirectories: true)
            Self.trimArchives(keeping: 8)
            try response.data.write(to: local, options: .atomic)
            return local
        }
        archiveDownloads[url] = task
        defer { archiveDownloads[url] = nil }
        return try await task.value
    }

    private static func trimArchives(keeping limit: Int) {
        let fm = FileManager.default
        let files = (try? fm.contentsOfDirectory(at: archiveFolder, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        guard files.count > limit else { return }
        func date(_ file: URL) -> Date {
            (try? file.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
        }
        for file in files.sorted(by: { date($0) < date($1) }).prefix(files.count - limit) { try? fm.removeItem(at: file) }
    }

    private func archive(at url: URL) throws -> ZipArchive {
        // A file that was replaced since (in the Files app, for example) is opened again.
        let attributes = try? FileManager.default.attributesOfItem(atPath: url.path(percentEncoded: false))
        let changed = attributes?[.modificationDate] as? Date
        if let known = archives[url], known.changed == changed { return known.archive }
        let archive = try ZipArchive(url: url)
        if archives.count > 4 { archives.removeAll() }
        archives[url] = (changed, archive)
        return archive
    }

    static func cacheKey(_ page: Page) -> String {
        switch page {
        case .remote(let url, _): url.absoluteString
        case .archiveEntry(let a, let e): "\(a.path)#\(e)"
        case .file(let url): url.path
        case .pdf(let url, let index): "\(url.path)#pdf\(index)"
        case .data(let data): "data-\(data.count)-\(data.sampledHash)"
        case .text(let text): "text-\(text.hashValue)"
        case .sourceImage(let url, let sourceId, _): "\(sourceId)#\(url.absoluteString)"
        case .remoteArchiveEntry(let url, let entry): "\(url.absoluteString)#\(entry)"
        }
    }

    /// Synchronous decode for local pages (also used to build local covers).
    nonisolated static func decodeLocal(_ page: Page, maxDimension: CGFloat) throws -> UIImage {
        switch page {
        case .file(let url):
            return try decode(try FileVault.read(url), maxDimension: maxDimension)
        case .data(let data):
            return try decode(data, maxDimension: maxDimension)
        case .archiveEntry(let archiveURL, let path):
            let archive = try ZipArchive(url: archiveURL)
            guard let entry = archive.entry(named: path) else { throw SourceError("Missing page") }
            return try decode(try archive.extract(entry), maxDimension: maxDimension)
        case .pdf(let url, let index):
            return try PDFPages.render(url, index: index, maxDimension: maxDimension)
        case .text(let text):
            return renderText(text)
        case .remote, .sourceImage, .remoteArchiveEntry:
            throw SourceError("Remote page needs async loading")
        }
    }

    /// The longest side to decode a picture at. Ordinary pages are capped at `limit`. A long webtoon strip is judged by
    /// its width instead (capping its height would shrink it to a blurry sliver), within what memory and the GPU allow.
    nonisolated static func decodeLimit(width: CGFloat, height: CGFloat, limit: CGFloat) -> CGFloat {
        let short = min(width, height), long = max(width, height)
        guard limit >= pageDimension, short > 0, long > limit, long / short > 2.2 else { return limit }
        let maxPixels: CGFloat = 24_000_000
        let scale = min(1, 1600 / short, 16_000 / long, (maxPixels / (short * long)).squareRoot())
        return max(limit, (long * scale).rounded(.down))
    }

    /// Downsampling decode via ImageIO keeps memory low for huge scans.
    nonisolated static func decode(_ data: Data, maxDimension: CGFloat) throws -> UIImage {
        try decode(data) { decodeLimit(width: $0, height: $1, limit: maxDimension) }
    }

    /// `limit` gets the picture's width and height and gives the longest side to decode it at.
    nonisolated private static func decode(_ data: Data, limit: (CGFloat, CGFloat) -> CGFloat) throws -> UIImage {
        let options = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithData(data as CFData, options) else {
            if let image = UIImage(data: data) { return image }
            throw SourceError("Unreadable image")
        }
        let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, options) as? [CFString: Any]
        let width = (properties?[kCGImagePropertyPixelWidth] as? NSNumber)?.doubleValue ?? 0
        let height = (properties?[kCGImagePropertyPixelHeight] as? NSNumber)?.doubleValue ?? 0
        let thumbOptions = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: limit(CGFloat(width), CGFloat(height)),
        ] as CFDictionary
        if let cg = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbOptions) {
            return UIImage(cgImage: cg)
        }
        if let image = UIImage(data: data) { return image }
        throw SourceError("Unreadable image")
    }

    nonisolated static func renderText(_ text: String) -> UIImage {
        let size = CGSize(width: 1000, height: 1400)
        return UIGraphicsImageRenderer(size: size).image { ctx in
            UIColor.systemBackground.setFill()
            ctx.fill(CGRect(origin: .zero, size: size))
            (text as NSString).draw(in: CGRect(x: 60, y: 60, width: 880, height: 1280), withAttributes: [
                .font: UIFont.systemFont(ofSize: 34), .foregroundColor: UIColor.label,
            ])
        }
    }

    /// Draws PDF pages, keeping the document being read open: opening it again for every page is slow for long books.
    private enum PDFPages {
        private static let lock = NSLock()
        nonisolated(unsafe) private static var open: (url: URL, document: PDFDocument)?

        static func render(_ url: URL, index: Int, maxDimension: CGFloat) throws -> UIImage {
            // PDFKit documents can't be used from two threads at once.
            try lock.withLock {
                if open?.url != url { open = PDFDocument(url: url).map { (url, $0) } }
                guard let page = open?.document.page(at: index) else { throw SourceError("Could not open PDF page") }
                var size = page.bounds(for: .cropBox).size
                if page.rotation % 180 != 0 { size = CGSize(width: size.height, height: size.width) }
                guard size.width > 0, size.height > 0 else { throw SourceError("Empty PDF page") }
                let limit = ImageLoader.decodeLimit(width: size.width * 4, height: size.height * 4, limit: maxDimension)
                let scale = min(limit / max(size.width, size.height), 4)
                return page.thumbnail(of: CGSize(width: size.width * scale, height: size.height * scale), for: .cropBox)
            }
        }

        static func close() { lock.withLock { open = nil } }
    }

    /// Empties every image cache: decoded pages, downloaded bytes, covers and fetched archives.
    func clearMemory() {
        cache.removeAllObjects()
        Self.dataCache.removeAllObjects()
        ThumbnailCache.clear()
        CoverStore.forgetPictures()
        PDFPages.close()
        archives.removeAll()
        try? FileManager.default.removeItem(at: Self.archiveFolder)
        // Copies left behind by versions before 0.5.0, which never found them again.
        let caches = URL.cachesDirectory
        for name in (try? FileManager.default.contentsOfDirectory(atPath: caches.path(percentEncoded: false))) ?? []
        where name.hasPrefix("archive-") && name.hasSuffix(".zip") {
            try? FileManager.default.removeItem(at: caches.appending(path: name))
        }
    }
}

/// Work that several callers can wait for at once. It is cancelled when the last of them stops waiting.
private actor Flights<Value: Sendable> {
    private var running: [String: (task: Task<Value, Error>, waiters: Int, id: Int)] = [:]
    private var last = 0

    func value(for key: String, start: @escaping @Sendable () async throws -> Value) async throws -> Value {
        if running[key] != nil {
            running[key]?.waiters += 1
        } else {
            last += 1
            running[key] = (Task { try await start() }, 1, last)
        }
        let (task, _, id) = running[key]!
        defer { if running[key]?.id == id { running[key] = nil } }
        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            Task {
                // A moment for a newer request to want the same: turning a page restarts the one that fetches ahead.
                try? await Task.sleep(for: .milliseconds(400))
                await self.leave(key, id)
            }
        }
    }

    private func leave(_ key: String, _ id: Int) {
        guard running[key]?.id == id else { return }
        running[key]?.waiters -= 1
        if let left = running[key], left.waiters <= 0 {
            left.task.cancel()
            running[key] = nil
        }
    }
}
