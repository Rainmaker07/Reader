import CryptoKit
import Foundation
import ImageIO
import Network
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

        var manga: Manga? { mangaData.flatMap { MangaCoder.decode($0) } }
        var chapter: Chapter? { chapterData.flatMap { try? JSONDecoder().decode(Chapter.self, from: $0) } }
    }

    struct Progress: Equatable {
        var done = 0
        var total = 0
        var isQueued: Bool { total == 0 }
    }

    struct Job: Codable, Sendable {
        let manga: Manga
        let chapter: Chapter
        /// Asked for by the app itself because the chapter is new.
        var automatic = false
        /// Its place in the queue.
        var order = 0.0
        /// Why the last try failed. Such a chapter waits until it is tried again by hand.
        var error: String?
        var id: String { DownloadManager.id(manga: manga, chapter: chapter) }
    }

    static let autoKey = "downloads.auto"
    static let wifiKey = "downloads.autoWifiOnly"
    static var autoDownloads: Bool { UserDefaults.standard.bool(forKey: autoKey) }
    private static var autoNeedsWifi: Bool { UserDefaults.standard.object(forKey: wifiKey) as? Bool ?? true }

    /// Finished downloads by id (`mangaKey|chapterId`).
    private(set) var records: [String: Record] = [:]
    /// Chapters waiting or downloading.
    private(set) var progress: [String: Progress] = [:]
    /// Why the last attempt for a chapter failed.
    private(set) var errors: [String: String] = [:]
    /// "Title · Chapter" for chapters waiting or downloading.
    private(set) var titles: [String: String] = [:]

    private var queue: [Job] = []
    /// Chapters that failed, so they can be tried again.
    private var failed: [String: Job] = [:]
    private var worker: Task<Void, Never>?
    private var current: Job?
    private var currentId: String? { current?.id }
    private var cancelled: Set<String> = []
    private var backgroundTask: UIBackgroundTaskIdentifier = .invalid

    private let root: URL
    /// The queue is on disk too, one file per chapter, so it goes on after the app was closed.
    private let queueRoot = URL.applicationSupportDirectory.appending(path: "DownloadQueue", directoryHint: .isDirectory)
    private let monitor = NWPathMonitor()
    /// Mobile data, a personal hotspot, or Low Data Mode.
    private var onCostlyNetwork = false

    private init() {
        let base = URL.applicationSupportDirectory.appending(path: "Downloads", directoryHint: .isDirectory)
        root = base
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(at: queueRoot, withIntermediateDirectories: true)
        loadRecords(cleanPartials: true)
        loadQueue()
        monitor.pathUpdateHandler = { [weak self] path in
            let costly = path.isExpensive || path.isConstrained
            Task { @MainActor in self?.networkChanged(costly: costly) }
        }
        monitor.start(queue: .global(qos: .utility))
    }

    private func networkChanged(costly: Bool) {
        if onCostlyNetwork != costly { onCostlyNetwork = costly }
        startWorker()
    }

    nonisolated static func id(manga: Manga, chapter: Chapter) -> String { "\(manga.key)|\(chapter.id)" }

    private static func folderName(_ id: String) -> String {
        SHA256.hash(data: Data(id.utf8)).prefix(12).map { String(format: "%02x", $0) }.joined()
    }

    private func folder(_ id: String) -> URL {
        root.appending(path: Self.folderName(id), directoryHint: .isDirectory)
    }

    /// Reads the finished chapters from disk. Folders that can't be opened right now (sealed with a key that isn't loaded) are skipped, never deleted.
    private func loadRecords(cleanPartials: Bool) {
        let fm = FileManager.default
        try? fm.setAttributes([.protectionKey: FileProtectionType.completeUnlessOpen], ofItemAtPath: root.path(percentEncoded: false))
        let folders = (try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []
        if cleanPartials {
            for folder in folders where folder.pathExtension == "partial" { try? fm.removeItem(at: folder) }
        }
        let found = Self.readRecords(in: folders.filter { $0.pathExtension != "partial" })
        records = Dictionary(found.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
    }

    /// Reads many records side by side; one after another held up the launch with a few hundred downloads.
    private nonisolated static func readRecords(in folders: [URL]) -> [Record] {
        let lock = NSLock()
        nonisolated(unsafe) var found: [Record] = []
        DispatchQueue.concurrentPerform(iterations: folders.count) { index in
            guard let data = try? FileVault.read(folders[index].appending(path: "record.json")),
                  let record = try? JSONDecoder.iso.decode(Record.self, from: data) else { return }
            lock.withLock { found.append(record) }
        }
        return found
    }

    /// Re-reads the downloads, for when library encryption unlocks or locks.
    func reload() {
        loadRecords(cleanPartials: false)
        if Vault.isEnabled {
            // Locked away again: they stay on disk until the library is next opened with its key.
            let hidden = queue.filter { VaultKeys.shared.key(adult: isAdult($0)) == nil }.map(\.id)
                + failed.values.filter { VaultKeys.shared.key(adult: isAdult($0)) == nil }.map(\.id)
            queue.removeAll { hidden.contains($0.id) }
            for id in hidden {
                progress[id] = nil
                errors[id] = nil
                failed[id] = nil
                titles[id] = nil
            }
        }
        loadQueue()
    }

    private func isAdult(_ job: Job) -> Bool { ContentAccess.shared.isAdult(sourceId: job.manga.sourceId, manga: job.manga) }

    // MARK: Queue on disk

    private func queueFile(_ id: String) -> URL { queueRoot.appending(path: "\(Self.folderName(id)).json") }

    private func store(_ job: Job) {
        // Throws while the key for it isn't loaded: then nothing is written, rather than its name in the clear.
        do { write(job, sealing: try Vault.shared.sealing(for: job.manga)) } catch {}
    }

    private func write(_ job: Job, sealing: FileVault.Sealing?) {
        guard let data = try? JSONEncoder().encode(job) else { return }
        try? FileVault.write(data, to: queueFile(job.id), sealing: sealing)
    }

    /// Adds what was still waiting when the app was closed or locked.
    private func loadQueue() {
        let files = (try? FileManager.default.contentsOfDirectory(at: queueRoot, includingPropertiesForKeys: nil)) ?? []
        let saved = files.compactMap { file in
            (try? FileVault.read(file)).flatMap { try? JSONDecoder().decode(Job.self, from: $0) }
        }.sorted { $0.order < $1.order }
        for job in saved {
            let id = job.id
            if records[id] != nil {
                try? FileManager.default.removeItem(at: queueFile(id))
                continue
            }
            guard progress[id] == nil, errors[id] == nil else { continue }
            titles[id] = "\(job.manga.title) · \(job.chapter.displayTitle)"
            if let error = job.error {
                errors[id] = error
                failed[id] = job
            } else {
                progress[id] = Progress()
                queue.append(job)
            }
        }
        startWorker()
    }

    /// Encrypts (or decrypts) every finished download in place.
    func reseal(encrypt: Bool) async {
        var jobs: [(URL, FileVault.Sealing?)] = []
        let fm = FileManager.default
        for folder in (try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? [] where folder.pathExtension != "partial" {
            guard let data = try? FileVault.read(folder.appending(path: "record.json")),
                  let record = try? JSONDecoder.iso.decode(Record.self, from: data) else { continue }
            if encrypt {
                let adult = ContentAccess.shared.isAdult(sourceId: record.sourceId, manga: record.manga)
                guard let key = VaultKeys.shared.key(adult: adult) else { continue }
                jobs.append((folder, FileVault.Sealing(adult: adult, key: key)))
            } else {
                jobs.append((folder, nil))
            }
        }
        let work = jobs
        await Task.detached(priority: .utility) {
            for (folder, sealing) in work { Self.reseal(folder: folder, to: sealing) }
        }.value
        for job in queue + failed.values { if encrypt { store(job) } else { write(job, sealing: nil) } }
        reload()
    }

    private nonisolated static func reseal(folder: URL, to sealing: FileVault.Sealing?) {
        let fm = FileManager.default
        for file in (try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? [] {
            guard let data = try? Data(contentsOf: file) else { continue }
            let sealed = FileVault.isSealed(data)
            if let sealing {
                guard !sealed else { continue }
                try? FileVault.write(data, to: file, sealing: sealing)
            } else if sealed, let plain = try? FileVault.unseal(data) {
                try? FileVault.write(plain, to: file, sealing: nil)
            }
        }
    }

    // MARK: Queries

    /// Whether the title of a chapter that is waiting, downloading or failed may be shown.
    func isVisible(_ id: String, hideAdult: Bool) -> Bool {
        guard let job = failed[id] ?? queue.first(where: { $0.id == id }) ?? current else { return false }
        return ContentAccess.shared.lists(job.manga, hideAdult: hideAdult)
    }

    /// Waiting for Wi-Fi, by the setting for automatic downloads.
    func waitsForWifi(_ id: String) -> Bool { queue.first { $0.id == id }.map(isHeld) ?? false }

    private func isHeld(_ job: Job) -> Bool { job.automatic && onCostlyNetwork && Self.autoNeedsWifi }

    /// Chapters waiting or downloading, in the order they are fetched.
    var activeIds: [String] { (current.map(\.id).map { [$0] } ?? []) + queue.map(\.id) }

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
            if url.pathExtension == "txt" {
                return (try? FileVault.read(url)).flatMap { String(data: $0, encoding: .utf8) }.map { .text($0) }
            }
            return .file(url)
        }
        return pages.isEmpty ? nil : pages
    }

    // MARK: Queue

    func download(_ chapters: [Chapter], of manga: Manga, automatic: Bool = false) {
        guard manga.sourceId != LocalSource.sourceId else { return }
        let now = Date.now.timeIntervalSinceReferenceDate
        for (index, chapter) in chapters.enumerated() {
            let id = Self.id(manga: manga, chapter: chapter)
            guard records[id] == nil, progress[id] == nil else { continue }
            clearError(id)
            titles[id] = "\(manga.title) · \(chapter.displayTitle)"
            progress[id] = Progress()
            let job = Job(manga: manga, chapter: chapter, automatic: automatic, order: now + Double(index) / 10_000)
            queue.append(job)
            store(job)
        }
        startWorker()
    }

    func clearError(_ id: String) {
        errors[id] = nil
        if failed.removeValue(forKey: id) != nil { try? FileManager.default.removeItem(at: queueFile(id)) }
    }

    func retry(_ id: String) {
        guard let job = failed[id] else { return }
        download([job.chapter], of: job.manga)
    }

    func cancel(_ id: String) {
        queue.removeAll { $0.id == id }
        try? FileManager.default.removeItem(at: queueFile(id))
        if currentId == id { cancelled.insert(id) } else { progress[id] = nil }
    }

    func cancelAll() {
        for id in activeIds { cancel(id) }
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
        guard worker == nil, queue.contains(where: { !isHeld($0) }) else { return }
        worker = Task { [weak self] in
            while let self, let place = self.queue.firstIndex(where: { !self.isHeld($0) }) {
                let job = self.queue.remove(at: place)
                self.current = job
                self.beginBackgroundTime()
                await self.process(job)
            }
            guard let self else { return }
            self.worker = nil
            self.endBackgroundTime()
        }
    }

    /// Asks for time to go on after leaving the app. When it runs out the app is paused, not the queue emptied:
    /// downloading goes on when the app is opened again.
    private func beginBackgroundTime() {
        guard backgroundTask == .invalid else { return }
        backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "Downloads") { [weak self] in
            // The system calls this on the main thread and ends the app unless the time is given back before it returns.
            MainActor.assumeIsolated { self?.endBackgroundTime() }
        }
    }

    private func endBackgroundTime() {
        guard backgroundTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(backgroundTask)
        backgroundTask = .invalid
    }

    private func process(_ job: Job) async {
        let id = job.id
        defer {
            current = nil
            cancelled.remove(id)
            progress[id] = nil
        }
        let fm = FileManager.default
        let finalFolder = folder(id)
        let partial = finalFolder.appendingPathExtension("partial")
        do {
            guard let source = await SourceManager.shared.loadedSource(id: job.manga.sourceId) else {
                throw SourceError("The source for this title is not installed.")
            }
            let sealing = try Vault.shared.sealing(for: job.manga)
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
            let used = headers
            try await withThrowingTaskGroup(of: Int64.self) { group in
                for (index, page) in pages.enumerated() {
                    // Three at a time, starting the next one as soon as one is done.
                    if index >= 3, let size = try await group.next() {
                        bytes += size
                        progress[id]?.done += 1
                    }
                    if cancelled.contains(id) { throw CancellationError() }
                    group.addTask { try await Self.save(page, index: index, to: partial, headers: used, sealing: sealing) }
                }
                for try await size in group {
                    bytes += size
                    progress[id]?.done += 1
                }
            }
            if cancelled.contains(id) { throw CancellationError() }
            // Encryption was turned on or off meanwhile: these pages are in the wrong form now.
            guard Vault.isEnabled == (sealing != nil) else {
                throw SourceError("Library encryption changed during this download. Try again.")
            }

            let record = Record(
                id: id, mangaKey: job.manga.key, sourceId: job.manga.sourceId, mangaTitle: job.manga.title,
                coverURL: job.manga.coverURL?.absoluteString, chapterId: job.chapter.id,
                chapterTitle: job.chapter.displayTitle, chapterNumber: job.chapter.number, pageCount: pages.count,
                bytes: bytes, completedAt: .now, mangaData: try? JSONEncoder().encode(job.manga),
                chapterData: try? JSONEncoder().encode(job.chapter))
            try FileVault.write(try JSONEncoder.iso.encode(record), to: partial.appending(path: "record.json"), sealing: sealing)
            try? fm.removeItem(at: finalFolder)
            try fm.moveItem(at: partial, to: finalFolder)
            records[id] = record
            try? fm.removeItem(at: queueFile(id))
        } catch is CancellationError {
            try? fm.removeItem(at: partial)
        } catch {
            try? fm.removeItem(at: partial)
            errors[id] = error.localizedDescription
            var job = job
            job.error = error.localizedDescription
            failed[id] = job
            store(job)
        }
    }

    private static func url(of page: Page) -> URL? {
        switch page {
        case .remote(let url, _), .sourceImage(let url, _, _): url
        default: nil
        }
    }

    /// Saves one page into `dir`, trying three times before giving up.
    private nonisolated static func save(_ page: Page, index: Int, to dir: URL, headers: [String: String], sealing: FileVault.Sealing?) async throws -> Int64 {
        let name = String(format: "%04d", index + 1)
        if case .text(let text) = page {
            let data = Data(text.utf8)
            try FileVault.write(data, to: dir.appending(path: "\(name).txt"), sealing: sealing)
            return Int64(data.count)
        }
        var lastError: Error = SourceError("Download failed")
        for attempt in 0..<3 {
            do {
                let data = try await ImageLoader.shared.fetchData(page, headers: headers)
                guard ImageLoader.isImage(data) else { throw SourceError("A page did not download as an image.") }
                try FileVault.write(data, to: dir.appending(path: "\(name).img"), sealing: sealing)
                return Int64(data.count)
            } catch {
                try Task.checkCancellation()
                lastError = error
                if attempt < 2 { try await Task.sleep(for: .milliseconds(500 * (attempt + 1))) }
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

    /// With library encryption on, lists are sealed with the key that matches the title's source.
    private static func sealingFor(_ mangaKey: String) -> FileVault.Sealing? {
        guard Vault.isEnabled else { return nil }
        let sourceId = mangaKey.components(separatedBy: "|").first ?? ""
        let adult = VaultKeys.shared.isAdultSource(sourceId)
        guard let key = VaultKeys.shared.key(adult: adult) else { return nil }
        return FileVault.Sealing(adult: adult, key: key)
    }

    static func save(_ chapters: [Chapter], for mangaKey: String) {
        guard !chapters.isEmpty, let data = try? JSONEncoder().encode(chapters) else { return }
        if Vault.isEnabled {
            // No key loaded (the app is locked): skip rather than write plain text.
            guard let sealing = sealingFor(mangaKey) else { return }
            try? FileVault.write(data, to: file(mangaKey), sealing: sealing)
        } else {
            try? data.write(to: file(mangaKey), options: .atomic)
        }
    }

    static func load(for mangaKey: String) -> [Chapter]? {
        guard let data = try? FileVault.read(file(mangaKey)) else { return nil }
        return try? JSONDecoder().decode([Chapter].self, from: data)
    }

    /// Deletes every saved list (they are only a cache) so none are left in the wrong form when encryption changes.
    static func removeAll() {
        try? FileManager.default.removeItem(at: root)
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    static func remove(for mangaKey: String) {
        try? FileManager.default.removeItem(at: file(mangaKey))
    }
}
