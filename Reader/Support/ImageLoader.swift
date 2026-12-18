import Foundation
import ImageIO
import PDFKit
import UIKit

/// Loads and decodes page images and covers from any origin, with an in-memory cache.
actor ImageLoader {
    static let shared = ImageLoader()

    private let cache: NSCache<NSString, UIImage> = {
        let c = NSCache<NSString, UIImage>()
        c.totalCostLimit = 256 << 20
        return c
    }()
    private var archives: [URL: ZipArchive] = [:]
    private var inFlight: [String: Task<UIImage, Error>] = [:]

    func image(for page: Page, headers: [String: String] = [:], maxDimension: CGFloat = 2400) async throws -> UIImage {
        let key = Self.cacheKey(page) as NSString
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
                let data = try archive.extract(entry)
                return try await Task.detached(priority: .userInitiated) { try Self.decode(data, maxDimension: maxDimension) }.value
            default:
                return try await Task.detached(priority: .userInitiated) { try Self.decodeLocal(page, maxDimension: maxDimension) }.value
            }
        }
        inFlight[key as String] = task
        defer { inFlight[key as String] = nil }
        let image = try await task.value
        cache.setObject(image, forKey: key, cost: Int(image.size.width * image.size.height * image.scale * image.scale * 4))
        return image
    }

    /// The original bytes of a page, before decoding. Used for display and for saving downloads.
    func fetchData(_ page: Page, headers: [String: String] = [:]) async throws -> Data {
        switch page {
        case .remote(let url, let pageHeaders):
            var request = URLRequest(url: url)
            headers.merging(pageHeaders) { $1 }.forEach { request.setValue($1, forHTTPHeaderField: $0) }
            let response = try await HTTP.send(request, image: true)
            guard (200..<400).contains(response.status) else { throw SourceError("Image HTTP \(response.status)") }
            return response.data
        case .sourceImage(let url, let sourceId, let context):
            let source = await MainActor.run { SourceManager.shared.source(id: sourceId) }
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
            let local = URL.cachesDirectory.appending(path: "archive-\(abs(url.absoluteString.hashValue)).zip")
            if !FileManager.default.fileExists(atPath: local.path(percentEncoded: false)) {
                try await HTTP.send(URLRequest(url: url)).data.write(to: local)
            }
            let archive = try self.archive(at: local)
            guard let entry = archive.entry(named: path) else { throw SourceError("Missing page") }
            return try archive.extract(entry)
        case .data(let data):
            return data
        case .file(let url):
            return try Data(contentsOf: url)
        case .archiveEntry(let archiveURL, let path):
            let archive = try self.archive(at: archiveURL)
            guard let entry = archive.entry(named: path) else { throw SourceError("Missing page") }
            return try archive.extract(entry)
        case .pdf, .text:
            throw SourceError("This page can't be saved as an image")
        }
    }

    private func archive(at url: URL) throws -> ZipArchive {
        if let a = archives[url] { return a }
        let a = try ZipArchive(url: url)
        if archives.count > 4 { archives.removeAll() }
        archives[url] = a
        return a
    }

    static func cacheKey(_ page: Page) -> String {
        switch page {
        case .remote(let url, _): url.absoluteString
        case .archiveEntry(let a, let e): "\(a.path)#\(e)"
        case .file(let url): url.path
        case .pdf(let url, let index): "\(url.path)#pdf\(index)"
        case .data(let data): "data-\(data.hashValue)"
        case .text(let text): "text-\(text.hashValue)"
        case .sourceImage(let url, let sourceId, _): "\(sourceId)#\(url.absoluteString)"
        case .remoteArchiveEntry(let url, let entry): "\(url.absoluteString)#\(entry)"
        }
    }

    /// Synchronous decode for local pages (also used to build local covers).
    nonisolated static func decodeLocal(_ page: Page, maxDimension: CGFloat) throws -> UIImage {
        switch page {
        case .file(let url):
            return try decode(try Data(contentsOf: url, options: .alwaysMapped), maxDimension: maxDimension)
        case .data(let data):
            return try decode(data, maxDimension: maxDimension)
        case .archiveEntry(let archiveURL, let path):
            let archive = try ZipArchive(url: archiveURL)
            guard let entry = archive.entry(named: path) else { throw SourceError("Missing page") }
            return try decode(try archive.extract(entry), maxDimension: maxDimension)
        case .pdf(let url, let index):
            guard let doc = PDFDocument(url: url), let pdfPage = doc.page(at: index) else { throw SourceError("Could not open PDF page") }
            let bounds = pdfPage.bounds(for: .mediaBox)
            let scale = min(maxDimension / max(bounds.width, bounds.height), 4)
            let size = CGSize(width: bounds.width * scale, height: bounds.height * scale)
            return pdfPage.thumbnail(of: size, for: .mediaBox)
        case .text(let text):
            return renderText(text)
        case .remote, .sourceImage, .remoteArchiveEntry:
            throw SourceError("Remote page needs async loading")
        }
    }

    /// Downsampling decode via ImageIO keeps memory low for huge scans.
    nonisolated static func decode(_ data: Data, maxDimension: CGFloat) throws -> UIImage {
        let options = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithData(data as CFData, options) else {
            if let image = UIImage(data: data) { return image }
            throw SourceError("Unreadable image")
        }
        let thumbOptions = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxDimension,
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

    func clearMemory() {
        cache.removeAllObjects()
        archives.removeAll()
    }
}
