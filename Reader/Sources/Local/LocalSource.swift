import Foundation
import PDFKit
import UIKit

/// Reads your own files: Documents/<Series>/<volume or chapter>.cbz|.zip|.pdf or folders of images.
/// The Documents folder is visible in the Files app ("On My iPhone › Hardback"), so you can drop files there too.
final class LocalSource: MangaSource, @unchecked Sendable {
    static let sourceId = "local"

    let info = SourceInfo(
        id: LocalSource.sourceId, name: "Local Library", version: "1.0", language: "multi",
        iconURL: nil, kind: .builtin, summary: "Your own CBZ, ZIP, PDF and image folders.")

    static var root: URL {
        URL.documentsDirectory
    }

    static var coverCache: URL {
        let url = URL.cachesDirectory.appending(path: "LocalCovers", directoryHint: .isDirectory)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private let fm = FileManager.default

    // MARK: Listing

    func search(query: String, page: Int, next: String?) async throws -> SearchResults {
        let items = try allSeries().filter {
            query.isEmpty || $0.title.localizedCaseInsensitiveContains(query)
        }
        return SearchResults(items: items, hasMore: false, next: nil)
    }

    func allSeries() throws -> [Manga] {
        // Throws when the folder can't be read, so that isn't mistaken for every file having been removed.
        let contents = try fm.contentsOfDirectory(at: Self.root, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles])
        var result: [Manga] = []
        for url in contents.sorted(by: { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }) {
            if url.lastPathComponent == "Inbox" { continue }
            if isDirectory(url) {
                guard !chapterURLs(in: url).isEmpty else { continue }
                result.append(series(for: url))
            } else if Self.isChapterFile(url) {
                result.append(series(for: url))
            }
        }
        return result
    }

    private func series(for url: URL) -> Manga {
        let id = url.lastPathComponent
        let title = isDirectory(url) ? id : url.deletingPathExtension().lastPathComponent
        return Manga(sourceId: Self.sourceId, id: id, title: title, coverURL: cover(for: url), url: url)
    }

    func mangaDetails(_ manga: Manga) async throws -> Manga {
        let url = Self.root.appending(path: manga.id)
        var m = manga
        m.coverURL = cover(for: url)
        let count = isDirectory(url) ? chapterURLs(in: url).count : 1
        m.summary = "\(count) item\(count == 1 ? "" : "s") stored on this device."
        m.status = .unknown
        return m
    }

    func chapters(for manga: Manga) async throws -> [Chapter] {
        let url = Self.root.appending(path: manga.id)
        let files = isDirectory(url) ? chapterURLs(in: url) : [url]
        let list: [Chapter] = files.enumerated().map { index, file in
            let name = file.deletingPathExtension().lastPathComponent
            let parsed = Self.parseNumbers(name)
            let relative = file == url ? manga.id : "\(manga.id)/\(file.lastPathComponent)"
            return Chapter(
                id: relative,
                title: name,
                number: parsed.chapter ?? (parsed.volume == nil ? Double(index + 1) : nil),
                volume: parsed.volume,
                date: (try? file.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate,
                url: file)
        }
        return Array(list.reversed())
    }

    func pages(for manga: Manga, chapter: Chapter) async throws -> [Page] {
        let url = Self.root.appending(path: chapter.id)
        return try Self.pages(at: url)
    }

    static func pages(at url: URL) throws -> [Page] {
        var isDir: ObjCBool = false
        FileManager.default.fileExists(atPath: url.path(percentEncoded: false), isDirectory: &isDir)
        if isDir.boolValue {
            let images = (try FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]))
                .filter { ZipArchive.isImage($0.lastPathComponent) }
                .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
            return images.map { .file($0) }
        }
        switch url.pathExtension.lowercased() {
        case "pdf":
            guard let doc = PDFDocument(url: url) else { throw SourceError("Could not open PDF") }
            return (0..<doc.pageCount).map { .pdf(url, index: $0) }
        case "cbz", "zip":
            let archive = try ZipArchive(url: url)
            return archive.imageEntries.map { .archiveEntry(archive: url, entry: $0.path) }
        default:
            if ZipArchive.isImage(url.lastPathComponent) { return [.file(url)] }
            throw SourceError("Unsupported file type: .\(url.pathExtension)")
        }
    }

    // MARK: Helpers

    static let chapterExtensions: Set<String> = ["cbz", "zip", "pdf"]

    static func isChapterFile(_ url: URL) -> Bool {
        chapterExtensions.contains(url.pathExtension.lowercased())
    }

    private func isDirectory(_ url: URL) -> Bool {
        (try? url.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory ?? false
    }

    private func chapterURLs(in folder: URL) -> [URL] {
        let items = (try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles])) ?? []
        var chapters = items.filter { Self.isChapterFile($0) }
        // Sub-folders that contain images are chapters too.
        chapters += items.filter { isDirectory($0) && ((try? fm.contentsOfDirectory(atPath: $0.path(percentEncoded: false)))?.contains { ZipArchive.isImage($0) } ?? false) }
        // A folder that directly contains images is a single chapter.
        if chapters.isEmpty, items.contains(where: { ZipArchive.isImage($0.lastPathComponent) }) {
            chapters = [folder]
        }
        return chapters.sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
    }

    /// Cover = first page of the first chapter, cached as a JPEG thumbnail.
    private func cover(for url: URL) -> URL? {
        let safe = url.lastPathComponent.replacingOccurrences(of: "/", with: "_")
        let target = Self.coverCache.appending(path: "\(safe).jpg")
        if fm.fileExists(atPath: target.path(percentEncoded: false)) { return target }
        let first = isDirectory(url) ? chapterURLs(in: url).first : url
        guard let first, let page = try? Self.pages(at: first).first,
              let image = try? ImageLoader.decodeLocal(page, maxDimension: 600),
              let jpeg = image.jpegData(compressionQuality: 0.8) else { return nil }
        try? jpeg.write(to: target)
        return target
    }

    private static func pattern(_ text: String) -> NSRegularExpression? { try? NSRegularExpression(pattern: text, options: .caseInsensitive) }
    private static let volumePattern = pattern(#"(?:\bv|vol\.?|volume)\s*(\d+(?:\.\d+)?)"#)
    private static let chapterPattern = pattern(#"(?:\bc|ch\.?|chapter|#)\s*(\d+(?:\.\d+)?)"#)
    private static let trailingPattern = pattern(#"(\d+(?:\.\d+)?)\D*$"#)

    static func parseNumbers(_ name: String) -> (volume: Double?, chapter: Double?) {
        func match(_ regex: NSRegularExpression?) -> Double? {
            guard let regex,
                  let m = regex.firstMatch(in: name, range: NSRange(name.startIndex..., in: name)),
                  let r = Range(m.range(at: 1), in: name) else { return nil }
            return Double(name[r])
        }
        let volume = match(volumePattern)
        let chapter = match(chapterPattern)
        if volume == nil && chapter == nil, let trailing = match(trailingPattern) {
            return (nil, trailing)
        }
        return (volume, chapter)
    }

    // MARK: Import

    /// Copies picked files into the library. Files are grouped into a series folder by their name.
    static func importFiles(_ urls: [URL]) throws -> Int {
        var imported = 0
        for url in urls {
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            let name = url.deletingPathExtension().lastPathComponent
            let seriesName = guessSeriesName(name)
            let folder = root.appending(path: seriesName, directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let destination = folder.appending(path: url.lastPathComponent)
            // Picking a file that is already in the library must not delete it before copying it.
            if url.resolvingSymlinksInPath().path != destination.resolvingSymlinksInPath().path {
                // Copied next to its place first, so a copy that fails leaves the old file alone.
                let copy = folder.appending(path: ".importing-\(UUID().uuidString)")
                do {
                    try FileManager.default.copyItem(at: url, to: copy)
                    try? FileManager.default.removeItem(at: destination)
                    try FileManager.default.moveItem(at: copy, to: destination)
                } catch {
                    try? FileManager.default.removeItem(at: copy)
                    throw error
                }
            }
            // Invalidate cached cover for the series.
            try? FileManager.default.removeItem(at: coverCache.appending(path: "\(seriesName).jpg"))
            imported += 1
        }
        return imported
    }

    static func guessSeriesName(_ fileName: String) -> String {
        var name = fileName
        let patterns = [#"[\(\[].*?[\)\]]"#, #"(?i)\b(v|vol\.?|volume|c|ch\.?|chapter)\s*\d+.*$"#, #"[-_ ]+\d+(\.\d+)?\s*$"#]
        for p in patterns {
            name = name.replacingOccurrences(of: p, with: "", options: .regularExpression)
        }
        name = name.replacingOccurrences(of: "_", with: " ").trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: "-")))
        return name.isEmpty ? fileName : name
    }
}
