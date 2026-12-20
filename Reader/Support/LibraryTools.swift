import BackgroundTasks
import Foundation
import SwiftData
import SwiftUI
import UniformTypeIdentifiers
import UserNotifications

// MARK: - Library updates

/// Checks library titles for new chapters and keeps their unread counts right.
@MainActor
enum LibraryUpdater {
    struct Summary {
        var checked = 0
        var failed = 0
        /// Titles that gained chapters, with how many.
        var updated: [(title: String, count: Int)] = []
        var newChapters: Int { updated.reduce(0) { $0 + $1.count } }
    }

    static let lastRefreshKey = "library.lastRefresh"
    static let notifyKey = "library.notify"

    /// Unread chapters for a title given its chapter list and the ids already read.
    static func unread(_ chapters: [Chapter], read: Set<String>) -> Int {
        chapters.filter { !read.contains($0.id) }.count
    }

    /// Re-reads each title's chapter list from its source (three at a time).
    @discardableResult
    static func refresh(context: ModelContext, notify: Bool = false) async -> Summary {
        let entries = ((try? context.fetch(FetchDescriptor<LibraryEntry>())) ?? [])
            .filter { $0.sourceId != LocalSource.sourceId }
        let completed = (try? context.fetch(FetchDescriptor<ChapterProgress>(predicate: #Predicate { $0.completed }))) ?? []
        let readByManga = Dictionary(grouping: completed, by: \.mangaKey).mapValues { Set($0.map(\.chapterId)) }

        var summary = Summary()
        var index = 0
        while index < entries.count, !Task.isCancelled {
            let batch = Array(entries[index..<min(index + 3, entries.count)])
            index += 3
            let results = await withTaskGroup(of: (String, Result<[Chapter], Error>).self) { group -> [String: Result<[Chapter], Error>] in
                for entry in batch {
                    let manga = entry.manga
                    let key = entry.key
                    group.addTask {
                        guard let source = await SourceManager.shared.source(id: manga.sourceId) else {
                            return (key, .failure(SourceError("Source not installed")))
                        }
                        do { return (key, .success(try await source.chapters(for: manga))) } catch { return (key, .failure(error)) }
                    }
                }
                var collected: [String: Result<[Chapter], Error>] = [:]
                for await (key, result) in group { collected[key] = result }
                return collected
            }
            for entry in batch {
                summary.checked += 1
                switch results[entry.key] {
                case .success(let chapters)?:
                    ChapterCache.save(chapters, for: entry.key)
                    let gained = entry.lastChapterCount > 0 ? max(0, chapters.count - entry.lastChapterCount) : 0
                    if gained > 0 { summary.updated.append((entry.title, gained)) }
                    entry.lastChapterCount = chapters.count
                    entry.unreadCount = unread(chapters, read: readByManga[entry.key] ?? [])
                    entry.lastCheckedAt = .now
                case .failure?, nil:
                    summary.failed += 1
                }
            }
        }
        UserDefaults.standard.set(Date.now.timeIntervalSince1970, forKey: lastRefreshKey)
        if notify, UserDefaults.standard.bool(forKey: notifyKey), !summary.updated.isEmpty {
            await postNotification(summary)
        }
        return summary
    }

    /// Recounts unread chapters from the cached chapter lists, with no network.
    static func recount(context: ModelContext) {
        let entries = (try? context.fetch(FetchDescriptor<LibraryEntry>())) ?? []
        let completed = (try? context.fetch(FetchDescriptor<ChapterProgress>(predicate: #Predicate { $0.completed }))) ?? []
        let readByManga = Dictionary(grouping: completed, by: \.mangaKey).mapValues { Set($0.map(\.chapterId)) }
        for entry in entries {
            if let chapters = ChapterCache.load(for: entry.key) {
                entry.unreadCount = unread(chapters, read: readByManga[entry.key] ?? [])
            }
        }
    }

    /// Marks every known chapter of a title as read (or unread). Returns false when no chapter list is known yet.
    @discardableResult
    static func markAll(_ entry: LibraryEntry, read: Bool, context: ModelContext) -> Bool {
        guard let chapters = ChapterCache.load(for: entry.key), !chapters.isEmpty else { return false }
        let manga = entry.manga
        let mangaKey = entry.key
        let existing = (try? context.fetch(FetchDescriptor<ChapterProgress>(predicate: #Predicate { $0.mangaKey == mangaKey }))) ?? []
        var byChapter = Dictionary(existing.map { ($0.chapterId, $0) }, uniquingKeysWith: { a, _ in a })
        for chapter in chapters {
            let record = byChapter[chapter.id] ?? {
                let created = ChapterProgress(manga: manga, chapter: chapter)
                context.insert(created)
                byChapter[chapter.id] = created
                return created
            }()
            record.completed = read
            if !read { record.page = 0 }
            record.updatedAt = .now
        }
        entry.unreadCount = read ? 0 : chapters.count
        return true
    }

    private static func postNotification(_ summary: Summary) async {
        let center = UNUserNotificationCenter.current()
        let settings = await center.notificationSettings()
        guard settings.authorizationStatus == .authorized else { return }
        let content = UNMutableNotificationContent()
        if summary.updated.count == 1, let first = summary.updated.first {
            content.title = first.title
            content.body = first.count == 1 ? "1 new chapter" : "\(first.count) new chapters"
        } else {
            content.title = "New chapters"
            let names = summary.updated.prefix(3).map(\.title).joined(separator: ", ")
            content.body = "\(summary.newChapters) new chapters in \(summary.updated.count) titles: \(names)"
        }
        content.sound = .default
        let request = UNNotificationRequest(identifier: "library-update", content: content,
                                            trigger: UNTimeIntervalNotificationTrigger(timeInterval: 1, repeats: false))
        try? await center.add(request)
    }

    static func requestNotificationPermission() async -> Bool {
        (try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .badge, .sound])) ?? false
    }
}

/// Schedules the system to wake the app now and then to check for new chapters.
enum BackgroundRefresh {
    static let identifier = "io.github.rainmaker07.reader.refresh"

    /// Call once, before the app finishes launching.
    @MainActor
    static func register() {
        BGTaskScheduler.shared.register(forTaskWithIdentifier: identifier, using: nil) { task in
            guard let task = task as? BGAppRefreshTask else { return }
            schedule()
            let work = Task { @MainActor in
                // With library encryption on and the app locked, this opens only the everyday part of the library.
                if let session = Vault.shared.backgroundSession() {
                    let context = ModelContext(session.container)
                    await LibraryUpdater.refresh(context: context, notify: true)
                    try? context.save()
                    session.commit()
                }
                task.setTaskCompleted(success: !Task.isCancelled)
            }
            task.expirationHandler = { work.cancel() }
        }
    }

    static func schedule() {
        let request = BGAppRefreshTaskRequest(identifier: identifier)
        request.earliestBeginDate = Date(timeIntervalSinceNow: 4 * 3600)
        try? BGTaskScheduler.shared.submit(request)
    }
}

// MARK: - Backup and restore

/// Everything worth keeping when moving to a new phone: the library, shelves, reading progress,
/// and the extension repositories and installed extensions (reinstalled from their repositories).
struct Backup: Codable {
    struct Entry: Codable {
        var key: String, sourceId: String, mangaId: String, title: String
        var coverURLString: String?
        var mangaData: Data?
        var addedAt: Date
        var lastReadAt: Date?
        var categoryIds: [String]
        var lastChapterCount: Int
        var unreadCount: Int
        var lastCheckedAt: Date?
    }

    struct Category: Codable {
        var id: String, name: String, order: Int
        var colorName: String?
    }

    struct Progress: Codable {
        var key: String, mangaKey: String, sourceId: String, mangaId: String, chapterId: String
        var mangaTitle: String, chapterTitle: String
        var coverURLString: String?
        var mangaData: Data?, chapterData: Data?
        var page: Int, pageCount: Int
        var completed: Bool
        var updatedAt: Date
    }

    struct Repository: Codable {
        var url: String
    }

    struct Extension: Codable {
        var kind: String
        var sourceId: String
        var repository: String
    }

    var version = 1
    var createdAt = Date.now
    var entries: [Entry] = []
    var categories: [Category] = []
    var progress: [Progress] = []
    var repositories: [Repository] = []
    var extensions: [Extension] = []
}

struct BackupDocument: FileDocument {
    static var readableContentTypes: [UTType] { [.json] }
    var data: Data

    init(data: Data) { self.data = data }

    init(configuration: ReadConfiguration) throws {
        guard let data = configuration.file.regularFileContents else { throw CocoaError(.fileReadCorruptFile) }
        self.data = data
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper { FileWrapper(regularFileWithContents: data) }
}

@MainActor
enum BackupManager {
    /// The library, shelves and reading progress in a context, as backup records.
    static func libraryBackup(_ context: ModelContext) -> Backup {
        var backup = Backup()
        backup.entries = ((try? context.fetch(FetchDescriptor<LibraryEntry>())) ?? []).map {
            .init(key: $0.key, sourceId: $0.sourceId, mangaId: $0.mangaId, title: $0.title, coverURLString: $0.coverURLString,
                  mangaData: $0.mangaData, addedAt: $0.addedAt, lastReadAt: $0.lastReadAt, categoryIds: $0.categoryIds,
                  lastChapterCount: $0.lastChapterCount, unreadCount: $0.unreadCount, lastCheckedAt: $0.lastCheckedAt)
        }
        backup.categories = ((try? context.fetch(FetchDescriptor<LibraryCategory>())) ?? []).map {
            .init(id: $0.id, name: $0.name, order: $0.order, colorName: $0.colorName)
        }
        backup.progress = ((try? context.fetch(FetchDescriptor<ChapterProgress>())) ?? []).map {
            .init(key: $0.key, mangaKey: $0.mangaKey, sourceId: $0.sourceId, mangaId: $0.mangaId, chapterId: $0.chapterId,
                  mangaTitle: $0.mangaTitle, chapterTitle: $0.chapterTitle, coverURLString: $0.coverURLString,
                  mangaData: $0.mangaData, chapterData: $0.chapterData, page: $0.page, pageCount: $0.pageCount,
                  completed: $0.completed, updatedAt: $0.updatedAt)
        }
        return backup
    }

    /// Makes a backup file. With a password the file is encrypted; without one it is plain JSON.
    static func make(context: ModelContext, manager: SourceManager, password: String = "") throws -> Data {
        var backup = libraryBackup(context)
        backup.repositories = manager.repositories.map { .init(url: $0.url.absoluteString) }
        backup.extensions = manager.installed.map { .init(kind: $0.info.kind.rawValue, sourceId: $0.info.id, repository: $0.repository?.absoluteString ?? "") }
        let encoder = JSONEncoder.iso
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(backup)
        return password.isEmpty ? data : try BackupCrypto.encrypt(data, password: password)
    }

    struct RestoreResult {
        var entries = 0
        var categories = 0
        var progress = 0
        var repositories = 0
        var extensions = 0
        var failures: [String] = []
    }

    /// Merges library records into a context. Nothing is deleted; newer reading progress wins.
    @discardableResult
    static func merge(_ backup: Backup, into context: ModelContext) -> RestoreResult {
        var result = RestoreResult()

        let existingCategories = Dictionary(((try? context.fetch(FetchDescriptor<LibraryCategory>())) ?? []).map { ($0.id, $0) },
                                            uniquingKeysWith: { a, _ in a })
        for category in backup.categories where existingCategories[category.id] == nil {
            context.insert(LibraryCategory(name: category.name, order: category.order,
                                           colorName: category.colorName ?? "indigo", id: category.id))
            result.categories += 1
        }

        let existingEntries = Dictionary(((try? context.fetch(FetchDescriptor<LibraryEntry>())) ?? []).map { ($0.key, $0) },
                                         uniquingKeysWith: { a, _ in a })
        for item in backup.entries {
            if let entry = existingEntries[item.key] {
                entry.categoryIds = Array(Set(entry.categoryIds + item.categoryIds))
                if let read = item.lastReadAt, read > (entry.lastReadAt ?? .distantPast) { entry.lastReadAt = read }
                continue
            }
            let manga = item.mangaData.flatMap { try? JSONDecoder().decode(Manga.self, from: $0) }
                ?? Manga(sourceId: item.sourceId, id: item.mangaId, title: item.title, coverURL: item.coverURLString.flatMap(URL.init(string:)))
            let entry = LibraryEntry(manga: manga)
            entry.addedAt = item.addedAt
            entry.lastReadAt = item.lastReadAt
            entry.categoryIds = item.categoryIds
            entry.lastChapterCount = item.lastChapterCount
            entry.unreadCount = item.unreadCount
            entry.lastCheckedAt = item.lastCheckedAt
            context.insert(entry)
            result.entries += 1
        }

        let existingProgress = Dictionary(((try? context.fetch(FetchDescriptor<ChapterProgress>())) ?? []).map { ($0.key, $0) },
                                          uniquingKeysWith: { a, _ in a })
        for item in backup.progress {
            if let record = existingProgress[item.key] {
                guard item.updatedAt > record.updatedAt else { continue }
                record.page = item.page
                record.pageCount = item.pageCount
                record.completed = item.completed
                record.updatedAt = item.updatedAt
                continue
            }
            let manga = item.mangaData.flatMap { try? JSONDecoder().decode(Manga.self, from: $0) }
                ?? Manga(sourceId: item.sourceId, id: item.mangaId, title: item.mangaTitle)
            let chapter = item.chapterData.flatMap { try? JSONDecoder().decode(Chapter.self, from: $0) }
                ?? Chapter(id: item.chapterId, title: item.chapterTitle)
            let record = ChapterProgress(manga: manga, chapter: chapter)
            record.page = item.page
            record.pageCount = item.pageCount
            record.completed = item.completed
            record.updatedAt = item.updatedAt
            context.insert(record)
            result.progress += 1
        }
        try? context.save()
        return result
    }

    /// Merges a backup into the current library, then reinstalls its repositories and extensions.
    static func restore(_ data: Data, context: ModelContext, manager: SourceManager, password: String = "") async throws -> RestoreResult {
        var data = data
        if BackupCrypto.isEncrypted(data) {
            guard !password.isEmpty else { throw SourceError("This backup is password protected.") }
            data = try BackupCrypto.decrypt(data, password: password)
        }
        guard let backup = try? JSONDecoder.iso.decode(Backup.self, from: data) else {
            throw SourceError("That file isn't a Hardback backup.")
        }
        var result = merge(backup, into: context)

        // Repositories and extensions need the network, so they come last and failures are only reported.
        for repository in backup.repositories where !manager.repositories.contains(where: { $0.url.absoluteString == repository.url }) {
            do {
                try await manager.addRepository(repository.url)
                result.repositories += 1
            } catch {
                result.failures.append("\(repository.url): \(error.localizedDescription)")
            }
        }
        if !backup.extensions.isEmpty { await manager.refreshRepositories() }
        for item in backup.extensions {
            guard !manager.installed.contains(where: { $0.info.id == item.sourceId && $0.info.kind.rawValue == item.kind }),
                  let ext = manager.available.first(where: { $0.sourceId == item.sourceId && $0.kind.rawValue == item.kind }) else { continue }
            do {
                try await manager.install(ext)
                result.extensions += 1
            } catch {
                result.failures.append("\(ext.name): \(error.localizedDescription)")
            }
        }
        return result
    }
}
