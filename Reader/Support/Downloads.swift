import CryptoKit
import Foundation
import ImageIO
import Observation
import UIKit

/// Chapters saved on the device for offline reading.
///
/// Each chapter is a folder in Application Support/Downloads holding its pages (`0001.img`, …;
/// text pages are `.txt`) and a `record.json`. The queue downloads one chapter at a time, a few pages at once.
@MainActor
@Observable
final class DownloadManager {
    static let shared = DownloadManager()

    struct Record: Codable, Hashable, Identifiable, Sendable {
        var id: String
        var mangaKey: String
        var sourceId: String
        var mangaTitle: String
        var coverURL: String?
        var chapterId: String
        var chapterTitle: String
        var chapterNumber: Double?
        var pageCount: Int
        var bytes: Int64
        var completedAt: Date
        var mangaData: Data?
        var chapterData: Data?

        var manga: Manga? { mangaData.flatMap { try? JSONDecoder().decode(Manga.self, from: $0) } }
        var chapter: Chapter? { chapterData.flatMap { try? JSONDecoder().decode(Chapter.self, from: $0) } }
    }

    struct Progress: Equatable {
        var done = 0
        var total = 0
        var isQueued: Bool { total == 0 }
    }

    private struct Job {
        let manga: Manga
        let chapter: Chapter
        var id: String { DownloadManager.id(manga: manga, chapter: chapter) }
    }

    /// Finished downloads by id (`mangaKey|chapterId`).
    private(set) var records: [String: Record] = [:]
    /// Chapters waiting or downloading.
    private(set) var progress: [String: Progress] = [:]
    /// Why the last attempt for a chapter failed.
    private(set) var errors: [String: String] = [:]
    /// "Title · Chapter" for chapters waiting or downloading.
    private(set) var titles: [String: String] = [:]

    private var queue: [Job] = []
    private var worker: Task<Void, Never>?
    private var currentId: String?
    private var cancelled: Set<String> = []
    private var backgroundTask: UIBackgroundTaskIdentifier = .invalid

    private let root: URL

    private init() {
        let base = URL.applicationSupportDirectory.appending(path: "Downloads", directoryHint: .isDirectory)
        root = base
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        loadRecords()
    }

    nonisolated static func id(manga: Manga, chapter: Chapter) -> String { "\(manga.key)|\(chapter.id)" }

    private static func folderName(_ id: String) -> String {
        SHA256.hash(data: Data(id.utf8)).prefix(12).map { String(format: "%02x", $0) }.joined()
    }

    private func folder(_ id: String) -> URL {
        root.appending(path: Self.folderName(id), directoryHint: .isDirectory)
    }

    private func loadRecords() {
        let fm = FileManager.default
        let folders = (try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []
        for folder in folders {
            if folder.pathExtension == "partial" {
                try? fm.removeItem(at: folder)
                continue
            }
            guard let data = try? Data(contentsOf: folder.appending(path: "record.json")),
                  let record = try? JSONDecoder.iso.decode(Record.self, from: data) else { continue }
            records[record.id] = record
        }
    }

    // MARK: Queries

    func isDownloaded(_ manga: Manga, _ chapter: Chapter) -> Bool { records[Self.id(manga: manga, chapter: chapter)] != nil }

    func state(_ manga: Manga, _ chapter: Chapter) -> Progress? { progress[Self.id(manga: manga, chapter: chapter)] }

    var totalBytes: Int64 { records.values.reduce(0) { $0 + $1.bytes } }

    func downloads(for mangaKey: String) -> [Record] {
        records.values.filter { $0.mangaKey == mangaKey }
    }

    /// Pages of a downloaded chapter, ready to display with no network.
    func localPages(mangaKey: String, chapterId: String) -> [Page]? {
        let id = "\(mangaKey)|\(chapterId)"
        guard records[id] != nil else { return nil }
        let dir = folder(id)
        let files = ((try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? [])
            .filter { ["img", "txt"].contains($0.pathExtension) }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        let pages = files.compactMap { url -> Page? in
            if url.pathExtension == "txt" { return (try? String(contentsOf: url, encoding: .utf8)).map { .text($0) } }
            return .file(url)
        }
        return pages.isEmpty ? nil : pages
    }

    // MARK: Queue

    func download(_ chapters: [Chapter], of manga: Manga) {
        guard manga.sourceId != LocalSource.sourceId else { return }
        for chapter in chapters {
            let id = Self.id(manga: manga, chapter: chapter)
            guard records[id] == nil, progress[id] == nil else { continue }
            errors[id] = nil
            titles[id] = "\(manga.title) · \(chapter.displayTitle)"
            progress[id] = Progress()
            queue.append(Job(manga: manga, chapter: chapter))
        }
        startWorker()
    }

    func clearError(_ id: String) { errors[id] = nil }

    func cancel(_ id: String) {
        queue.removeAll { $0.id == id }
        if currentId == id { cancelled.insert(id) } else { progress[id] = nil }
    }

    func cancelAll() {
        for job in queue { progress[job.id] = nil }
        queue.removeAll()
        if let currentId { cancelled.insert(currentId) }
    }

    func delete(_ id: String) {
        try? FileManager.default.removeItem(at: folder(id))
        records[id] = nil
    }

    func delete(mangaKey: String) {
        for record in downloads(for: mangaKey) { delete(record.id) }
    }

    func deleteAll() {
        cancelAll()
        for id in Array(records.keys) { delete(id) }
    }

    private func startWorker() {
        guard worker == nil else { return }
        backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "Downloads") { [weak self] in
            Task { @MainActor in self?.cancelAll() }
        }
        worker = Task { [weak self] in
            while let self, let job = self.queue.first {
                self.queue.removeFirst()
                await self.process(job)
            }
            guard let self else { return }
            self.worker = nil
            self.currentId = nil
            if self.backgroundTask != .invalid {
                UIApplication.shared.endBackgroundTask(self.backgroundTask)
                self.backgroundTask = .invalid
            }
        }
    }

    private func process(_ job: Job) async {
        let id = job.id
        currentId = id
        defer {
            currentId = nil
            cancelled.remove(id)
            progress[id] = nil
        }
        let fm = FileManager.default
        let finalFolder = folder(id)
        let partial = finalFolder.appendingPathExtension("partial")
        do {
            guard let source = SourceManager.shared.source(id: job.manga.sourceId) else {
                throw SourceError("The source for this title is not installed.")
            }
            let pages = try await source.pages(for: job.manga, chapter: job.chapter)
            guard !pages.isEmpty else { throw SourceError("This chapter has no pages.") }
            progress[id] = Progress(done: 0, total: pages.count)

            try? fm.removeItem(at: partial)
            try fm.createDirectory(at: partial, withIntermediateDirectories: true)

            var headers: [String: String] = [:]
            if let first = pages.compactMap({ Self.url(of: $0) }).first {
                headers = await source.imageHeaders(for: first)
            }

            var bytes: Int64 = 0
            let indices = Array(pages.indices)
            for start in stride(from: 0, to: indices.count, by: 3) {
                if cancelled.contains(id) { throw CancellationError() }
                let batch = indices[start..<min(start + 3, indices.count)]
                let used = headers
                try await withThrowingTaskGroup(of: Int64.self) { group in
                    for index in batch {
                        let page = pages[index]
                        group.addTask { try await Self.save(page, index: index, to: partial, headers: used) }
                    }
                    for try await size in group {
                        bytes += size
                        progress[id]?.done += 1
                    }
                }
            }

            let record = Record(
                id: id, mangaKey: job.manga.key, sourceId: job.manga.sourceId, mangaTitle: job.manga.title,
                coverURL: job.manga.coverURL?.absoluteString, chapterId: job.chapter.id,
                chapterTitle: job.chapter.displayTitle, chapterNumber: job.chapter.number, pageCount: pages.count,
                bytes: bytes, completedAt: .now, mangaData: try? JSONEncoder().encode(job.manga),
                chapterData: try? JSONEncoder().encode(job.chapter))
            try JSONEncoder.iso.encode(record).write(to: partial.appending(path: "record.json"))
            try? fm.removeItem(at: finalFolder)
            try fm.moveItem(at: partial, to: finalFolder)
            records[id] = record
        } catch is CancellationError {
            try? fm.removeItem(at: partial)
        } catch {
            try? fm.removeItem(at: partial)
            errors[id] = error.localizedDescription
        }
    }

    private static func url(of page: Page) -> URL? {
        switch page {
        case .remote(let url, _), .sourceImage(let url, _, _): url
        default: nil
        }
    }

    /// Saves one page into `dir`, trying twice before giving up.
    private nonisolated static func save(_ page: Page, index: Int, to dir: URL, headers: [String: String]) async throws -> Int64 {
        let name = String(format: "%04d", index + 1)
        if case .text(let text) = page {
            let data = Data(text.utf8)
            try data.write(to: dir.appending(path: "\(name).txt"))
            return Int64(data.count)
        }
        var lastError: Error = SourceError("Download failed")
        for attempt in 0..<2 {
            do {
                let data = try await ImageLoader.shared.fetchData(page, headers: headers)
                guard ImageLoader.isImage(data) else { throw SourceError("A page did not download as an image.") }
                try data.write(to: dir.appending(path: "\(name).img"))
                return Int64(data.count)
            } catch {
                lastError = error
                try await Task.sleep(for: .milliseconds(400 * (attempt + 1)))
            }
        }
        throw lastError
    }
}

extension ImageLoader {
    /// Whether ImageIO recognises the bytes as an image (so an HTML error page isn't saved as a page).
    nonisolated static func isImage(_ data: Data) -> Bool {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return false }
        return CGImageSourceGetCount(source) > 0
    }
}

extension JSONEncoder {
    static var iso: JSONEncoder {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601
        return e
    }
}

extension JSONDecoder {
    static var iso: JSONDecoder {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }
}

// MARK: - Chapter lists for offline use

/// The last chapter list seen for each title, so a title can be opened with no connection.
enum ChapterCache {
    private static let root: URL = {
        let url = URL.applicationSupportDirectory.appending(path: "ChapterCache", directoryHint: .isDirectory)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }()

    private static func file(_ mangaKey: String) -> URL {
        let hash = SHA256.hash(data: Data(mangaKey.utf8)).prefix(12).map { String(format: "%02x", $0) }.joined()
        return root.appending(path: "\(hash).json")
    }

    static func save(_ chapters: [Chapter], for mangaKey: String) {
        guard !chapters.isEmpty, let data = try? JSONEncoder().encode(chapters) else { return }
        try? data.write(to: file(mangaKey), options: .atomic)
    }

    static func load(for mangaKey: String) -> [Chapter]? {
        guard let data = try? Data(contentsOf: file(mangaKey)) else { return nil }
        return try? JSONDecoder().decode([Chapter].self, from: data)
    }

    static func remove(for mangaKey: String) {
        try? FileManager.default.removeItem(at: file(mangaKey))
    }
}
