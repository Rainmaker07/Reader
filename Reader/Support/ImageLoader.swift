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
    private var inFlight: [String: Task<UIImage, Error>] = [:]
    private var inFlightData: [String: Task<Data, Error>] = [:]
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
    nonisolated func cachedImage(for page: Page) -> UIImage? {
        cache.object(forKey: Self.imageKey(page, Self.pageDimension) as NSString)
    }

    private static func isRemote(_ page: Page) -> Bool {
        switch page {
        case .remote, .sourceImage, .remoteArchiveEntry: true
        default: false
        }
    }

    /// Warms the pages after the one being read: the first few are decoded, the rest are only downloaded.
    /// A few requests run at a time at low priority so reading stays smooth, and a newer call replaces an older one.
    func prefetch(_ pages: [Page], headers: [String: String], decodeAhead: Int = 3) {
        prefetchTask?.cancel()
        let low = ProcessInfo.processInfo.isLowPowerModeEnabled
        let list = pages.prefix(low ? 4 : 10)
        let concurrency = low ? 1 : 3
        let decode = low ? 1 : decodeAhead
        // Pages on the device only need decoding; there is nothing to download further ahead.
        guard list.enumerated().contains(where: { $0 < decode || Self.isRemote($1) }) else { return }
        prefetchTask = Task(priority: .utility) {
            await withTaskGroup(of: Void.self) { group in
                var running = 0
                for (index, page) in list.enumerated() where index < decode || Self.isRemote(page) {
                    if Task.isCancelled { break }
                    if running >= concurrency { await group.next(); running -= 1 }
                    group.addTask {
                        if index < decode { _ = try? await self.image(for: page, headers: headers) }
                        else { _ = try? await self.fetchData(page, headers: headers) }
                    }
                    running += 1
                }
                await group.waitForAll()
            }
        }
    }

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
        if let running = inFlight[key as String] { return try await running.value }

        let task = Task<UIImage, Error> {
            switch page {
            case .remote, .sourceImage, .remoteArchiveEntry:
                let data = try await self.fetchData(page, headers: headers)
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
        inFlight[key as String] = task
        defer { inFlight[key as String] = nil }
        let image = try await task.value
        if image.size.width > 0, image.size.height > 0 {
            Self.ratios.setObject(NSNumber(value: Double(image.size.width / image.size.height)), forKey: Self.cacheKey(page) as NSString)
        }
        cache.setObject(image, forKey: key, cost: Int(image.size.width * image.size.height * image.scale * image.scale * 4))
        return image
    }

    /// The size of the tiles pages are picked from.
    private static let tile = CGSize(width: 360, height: 540)

    /// The top of a page as a small tile. Decoding whole pages for that would fill the memory after a few rows:
    /// a long strip takes around 100 MB.
    func thumbnail(for page: Page, headers: [String: String] = [:]) async throws -> UIImage {
        let key = Self.thumbnailKey(page)
        if let cached = cache.object(forKey: key) { return cached }
        let small: UIImage
        switch page {
        case .pdf, .text:
            small = try await image(for: page, maxDimension: Self.tile.height)
        default:
            let data = try await fetchData(page, headers: headers)
            small = try await Task.detached(priority: .userInitiated) { try Self.decodeTop(data) }.value
        }
        cache.setObject(small, forKey: key, cost: Int(small.size.width * small.size.height * small.scale * small.scale * 4))
        return small
    }

    nonisolated func cachedThumbnail(for page: Page) -> UIImage? { cache.object(forKey: Self.thumbnailKey(page)) }

    private static func thumbnailKey(_ page: Page) -> NSString { "tile|\(cacheKey(page))" as NSString }

    /// Fills a tile's width and cuts off what is below it.
    nonisolated static func decodeTop(_ data: Data) throws -> UIImage {
        let options = [kCGImageSourceShouldCache: false] as CFDictionary
        var limit = tile.height
        if let source = CGImageSourceCreateWithData(data as CFData, options),
           let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, options) as? [CFString: Any],
           let width = (properties[kCGImagePropertyPixelWidth] as? NSNumber)?.doubleValue,
           let height = (properties[kCGImagePropertyPixelHeight] as? NSNumber)?.doubleValue, width > 0, height > 0 {
            let scale = max(tile.width / width, tile.height / height)
            // An extremely long strip gets a softer tile instead of a huge picture.
            limit = min(max(width, height) * min(scale, 1), pageDimension * 4)
        }
        let picture = try decodeExactly(data, longestSide: limit)
        guard let whole = picture.cgImage, CGFloat(whole.height) > CGFloat(whole.width) * 1.5,
              let top = whole.cropping(to: CGRect(x: 0, y: 0, width: CGFloat(whole.width), height: (CGFloat(whole.width) * 1.5).rounded())) else { return picture }
        // Drawn again, or the tile would keep the whole strip in memory.
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let size = CGSize(width: top.width, height: top.height)
        return UIGraphicsImageRenderer(size: size, format: format).image { _ in UIImage(cgImage: top).draw(in: CGRect(origin: .zero, size: size)) }
    }

    /// The original bytes of a page, before decoding. Used for display and for saving downloads.
    func fetchData(_ page: Page, headers: [String: String] = [:]) async throws -> Data {
        guard Self.isRemote(page) else { return try await fetchDataUncached(page, headers: headers) }
        let key = Self.cacheKey(page)
        if let hit = Self.dataCache.object(forKey: key as NSString) { return hit as Data }
        if let running = inFlightData[key] { return try await running.value }
        let task = Task<Data, Error> { try await self.fetchDataUncached(page, headers: headers) }
        inFlightData[key] = task
        defer { inFlightData[key] = nil }
        let data = try await task.value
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
        let name = SHA256.hash(data: Data(url.absoluteString.utf8)).prefix(16).map { String(format: "%02x", $0) }.joined()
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
        try decodeExactly(data) { decodeLimit(width: $0, height: $1, limit: maxDimension) }
    }

    nonisolated private static func decodeExactly(_ data: Data, longestSide: CGFloat) throws -> UIImage {
        try decodeExactly(data) { _, _ in longestSide }
    }

    /// `limit` gets the picture's width and height and gives the longest side to decode it at.
    nonisolated private static func decodeExactly(_ data: Data, limit: (CGFloat, CGFloat) -> CGFloat) throws -> UIImage {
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
