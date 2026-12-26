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

    private func isDirectory(_ url: URL) -> Bool { Self.isFolder(url) }

    private static func isFolder(_ url: URL) -> Bool {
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

    /// Covers made before this were smaller. They are made again once, in the same place.
    private static let largeCoversSince: Date = {
        let key = "local.largeCoversSince"
        if let date = UserDefaults.standard.object(forKey: key) as? Date { return date }
        let now = Date.now
        UserDefaults.standard.set(now, forKey: key)
        return now
    }()

    /// Cover = first page of the first chapter, cached as a JPEG thumbnail.
    private func cover(for url: URL) -> URL? {
        let safe = url.lastPathComponent.replacingOccurrences(of: "/", with: "_")
        let target = Self.coverCache.appending(path: "\(safe).jpg")
        // A cover older than its files (some were added or replaced since) is made again.
        func changed(_ file: URL) -> Date? {
            (try? fm.attributesOfItem(atPath: file.path(percentEncoded: false)))?[.modificationDate] as? Date
        }
        if let made = changed(target), made >= max(changed(url) ?? .distantPast, Self.largeCoversSince) { return target }
        let first = isDirectory(url) ? chapterURLs(in: url).first : url
        guard let first, let page = try? Self.pages(at: first).first,
              let image = try? ImageLoader.decodeLocal(page, maxDimension: CoverQuality.high.dimension),
              let jpeg = image.jpegData(compressionQuality: 0.8) else { return nil }
        try? jpeg.write(to: target, options: .atomic)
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

    /// Copies picked files into the library. Files are grouped into a series folder by their name;
    /// a folder that holds chapters becomes a series itself.
    static func importFiles(_ urls: [URL]) throws -> Int {
        var imported = 0
        for url in urls {
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            let found = chapters(toImport: url)
            guard !found.isEmpty else { throw SourceError("No chapters or images were found in “\(url.lastPathComponent)”.") }
            for item in found {
                try copy(item.file, toSeries: item.series)
                imported += 1
            }
        }
        return imported
    }

    /// The chapters in a picked file or folder, each with the series it belongs to.
    static func chapters(toImport url: URL) -> [(series: String, file: URL)] {
        guard isFolder(url) else {
            return [(guessSeriesName(url.deletingPathExtension().lastPathComponent), url)]
        }
        func contents(_ folder: URL) -> [URL] {
            (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles])) ?? []
        }
        func hasImages(_ list: [URL]) -> Bool { list.contains { ZipArchive.isImage($0.lastPathComponent) } }
        let inside = contents(url)
        let folders = inside.filter(isFolder)
        let imageFolders = folders.filter { hasImages(contents($0)) }
        let chapters = inside.filter { isChapterFile($0) && !isFolder($0) } + imageFolders
        if chapters.isEmpty, hasImages(inside) { return [(guessSeriesName(url.lastPathComponent), url)] }
        // Folders of chapters inside this one are series of their own.
        let others = folders.filter { !imageFolders.contains($0) }.flatMap { Self.chapters(toImport: $0) }
        return chapters.map { (url.lastPathComponent, $0) } + others
    }

    private static func copy(_ file: URL, toSeries series: String) throws {
        let fm = FileManager.default
        let folder = root.appending(path: series, directoryHint: .isDirectory)
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        let destination = folder.appending(path: file.lastPathComponent)
        // Picking a file that is already in the library must not delete it before copying it.
        if file.resolvingSymlinksInPath().path != destination.resolvingSymlinksInPath().path {
            // Copied next to its place first, so a copy that fails leaves the old file alone.
            let copy = folder.appending(path: ".importing-\(UUID().uuidString)")
            do {
                try fm.copyItem(at: file, to: copy)
                try? fm.removeItem(at: destination)
                try fm.moveItem(at: copy, to: destination)
            } catch {
                try? fm.removeItem(at: copy)
                throw error
            }
        }
        // The cover may come from this file now.
        try? fm.removeItem(at: coverCache.appending(path: "\(series).jpg"))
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
