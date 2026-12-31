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
        chapters.unread(read).count
    }

    /// The chapters that are new. A source can take one away as it adds another, so ids are compared, not just counts.
    /// Without the last list, or when nothing in it is still there (the source changed its ids), the counts decide.
    static func gained(_ chapters: [Chapter], since known: [Chapter]?, lastCount: Int) -> [Chapter] {
        guard lastCount > 0 else { return [] }
        let old = Set((known ?? []).map(\.id))
        let new = chapters.filter { !old.contains($0.id) }
        // The list is newest first.
        return new.count < chapters.count ? new : Array(chapters.prefix(max(0, chapters.count - lastCount)))
    }

    /// The ids of the chapters read, for the given titles (or all of them).
    private static func readIds(_ context: ModelContext, mangaKey: String? = nil) -> [String: Set<String>] {
        var filter = #Predicate<ChapterProgress> { $0.completed }
        if let key = mangaKey { filter = #Predicate<ChapterProgress> { $0.completed && $0.mangaKey == key } }
        let completed = (try? context.fetch(FetchDescriptor<ChapterProgress>(predicate: filter))) ?? []
        return Dictionary(grouping: completed, by: \.mangaKey).mapValues { Set($0.map(\.chapterId)) }
    }

    /// Records one title's answer. `chapters` is nil when its source failed; `known` is the list from last time.
    private static func apply(_ chapters: [Chapter]?, known: [Chapter]?, to entry: LibraryEntry, context: ModelContext, summary: inout Summary) {
        // The title can have been removed from the library while its source was answering.
        guard entry.modelContext != nil, !entry.isDeleted else { return }
        summary.checked += 1
        // A title doesn't lose all its chapters: an empty answer is a source that is having trouble.
        guard let chapters, !chapters.isEmpty || entry.lastChapterCount == 0 else {
            summary.failed += 1
            return
        }
        // Groups that are hidden for this title count neither as new nor as unread.
        let settings = TitleSettings.find(entry.key, in: context)
        let hidden = settings?.hiddenGroups ?? []
        let new = Self.gained(chapters, since: known, lastCount: entry.lastChapterCount).without(groups: hidden)
        // Read now, not at the start: chapters may have been read during the refresh.
        let read = readIds(context, mangaKey: entry.key)[entry.key] ?? []
        // Another group's copy of a chapter is not news, and needn't be downloaded twice.
        let wanted = Set(chapters.without(groups: hidden).unread(read).map(\.id))
        let fresh = new.filter { wanted.contains($0.id) }
        // A notification must not name a title that is hidden, by the restricted passcode or by the setting.
        let hideAdult = UserDefaults.standard.bool(forKey: ContentAccess.hideInLibraryKey)
        if !fresh.isEmpty, ContentAccess.shared.lists(entry, hideAdult: hideAdult) { summary.updated.append((entry.displayTitle, fresh.count)) }
        if !fresh.isEmpty, settings?.autoDownload ?? DownloadManager.autoDownloads {
            DownloadManager.shared.download(fresh.reversed(), of: entry.manga, automatic: true)
        }
        if entry.lastChapterCount != chapters.count { entry.lastChapterCount = chapters.count }
        let count = unread(chapters.without(groups: hidden), read: read)
        if entry.unreadCount != count { entry.unreadCount = count }
        entry.lastCheckedAt = .now
    }

    /// Re-reads each title's chapter list from its source, a few at a time.
    @discardableResult
    static func refresh(context: ModelContext, notify: Bool = false) async -> Summary {
        // Right after launch the extensions may still be starting.
        await SourceManager.shared.ready()
        let entries = ((try? context.fetch(FetchDescriptor<LibraryEntry>())) ?? [])
            .filter { $0.sourceId != LocalSource.sourceId }

        var summary = Summary()
        await withTaskGroup(of: (Int, [Chapter]?, [Chapter]?).self) { group in
            var next = 0
            while next < entries.count, !Task.isCancelled {
                if next >= 5, let (index, chapters, known) = await group.next() {
                    apply(chapters, known: known, to: entries[index], context: context, summary: &summary)
                }
                let index = next
                next += 1
                let entry = entries[index]
                guard entry.modelContext != nil, !entry.isDeleted else { continue }
                let manga = entry.manga
                group.addTask {
                    guard let source = await SourceManager.shared.source(id: manga.sourceId),
                          let chapters = try? await source.chapters(for: manga).uniqued() else { return (index, nil, nil) }
                    let known = ChapterCache.load(for: manga.key)?.uniqued()
                    if known != chapters { ChapterCache.save(chapters, for: manga.key) }
                    return (index, chapters, known)
                }
            }
            for await (index, chapters, known) in group {
                apply(chapters, known: known, to: entries[index], context: context, summary: &summary)
            }
        }
        // Only a refresh that worked counts, so one with no connection is tried again.
        if !Task.isCancelled, summary.checked > summary.failed {
            UserDefaults.standard.set(Date.now.timeIntervalSince1970, forKey: lastRefreshKey)
        }
        if notify, UserDefaults.standard.bool(forKey: notifyKey), !summary.updated.isEmpty {
            await postNotification(summary)
        }
        return summary
    }

    /// Recounts unread chapters from the cached chapter lists, with no network. With `keys`, only for those titles.
    static func recount(context: ModelContext, keys: Set<String>? = nil) {
        let entries = ((try? context.fetch(FetchDescriptor<LibraryEntry>())) ?? []).filter { keys?.contains($0.key) ?? true }
        guard !entries.isEmpty else { return }
        let read = readIds(context, mangaKey: entries.count == 1 ? entries[0].key : nil)
        for entry in entries {
            if let chapters = ChapterCache.load(for: entry.key)?.uniqued() {
                let hidden = TitleSettings.find(entry.key, in: context)?.hiddenGroups ?? []
                let count = unread(chapters.without(groups: hidden), read: read[entry.key] ?? [])
                if entry.unreadCount != count { entry.unreadCount = count }
            }
        }
    }

    /// Marks every known chapter of a title as read (or unread). Returns false when no chapter list is known yet.
    @discardableResult
    static func markAll(_ entry: LibraryEntry, read: Bool, context: ModelContext) -> Bool {
        guard let chapters = ChapterCache.load(for: entry.key)?.uniqued(), !chapters.isEmpty else { return false }
        let manga = entry.manga
        let mangaData = ChapterProgress.encoded(manga)
        let mangaKey = entry.key
        let existing = (try? context.fetch(FetchDescriptor<ChapterProgress>(predicate: #Predicate { $0.mangaKey == mangaKey }))) ?? []
        var byChapter = Dictionary(existing.map { ($0.chapterId, $0) }, uniquingKeysWith: { a, _ in a })
        for chapter in chapters {
            // A chapter without a record is unread already.
            if !read, byChapter[chapter.id] == nil { continue }
            let record = byChapter[chapter.id] ?? {
                let created = ChapterProgress(manga: manga, chapter: chapter, mangaData: mangaData)
                // Marked, not read: it stays out of History and Continue Reading.
                created.updatedAt = .distantPast
                context.insert(created)
                byChapter[chapter.id] = created
                return created
            }()
            record.completed = read
            if !read { record.page = 0 }
        }
        let hidden = TitleSettings.find(mangaKey, in: context)?.hiddenGroups ?? []
        entry.unreadCount = read ? 0 : unread(chapters.without(groups: hidden), read: [])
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
        BGTaskScheduler.shared.register(forTaskWithIdentifier: identifier, using: .main) { task in
            guard let task = task as? BGAppRefreshTask else { return }
            schedule()
            let finish = MainActor.assumeIsolated { Finish(task) }
            let work = Task { @MainActor in
                // With library encryption on and the app locked, this opens only the everyday part of the library.
                if let session = Vault.shared.backgroundSession() {
                    let context = ModelContext(session.container)
                    await LibraryUpdater.refresh(context: context, notify: true)
                    try? context.save()
                    session.commit()
                }
                finish(success: !Task.isCancelled)
            }
            // The system ends the app if it isn't told in time, and a source can be slow to notice it was cancelled.
            task.expirationHandler = {
                work.cancel()
                Task { @MainActor in finish(success: false) }
            }
        }
    }

    /// Reports a background task as done exactly once.
    @MainActor
    private final class Finish {
        private var task: BGAppRefreshTask?
        init(_ task: BGAppRefreshTask) { self.task = task }
        func callAsFunction(success: Bool) {
            task?.setTaskCompleted(success: success)
            task = nil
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
        var customTitle: String?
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

    struct Favorite: Codable {
        var key: String, mangaKey: String, sourceId: String, chapterId: String
        var mangaTitle: String, chapterTitle: String
        var coverURLString: String?
        var mangaData: Data?, chapterData: Data?
        var categoryIds: [String]
        var addedAt: Date
        var coverData: Data?
    }

    struct Title: Codable {
        var key: String, sourceId: String
        var mangaData: Data?
        var readingMode: String?, language: String?
        var unreadOnly: Bool, downloadedOnly: Bool, oldestFirst: Bool
        var hiddenGroups: [String]
        var autoDownload: Bool?
    }

    struct Day: Codable {
        var day: String
        var pages: Int, chapters: Int, seconds: Int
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
    /// Nil in files made before 0.9.0, which must still open.
    var favorites: [Favorite]?
    /// These three are nil in files made before 0.12.0. The settings are only in files saved by hand.
    var titles: [Title]?
    var days: [Day]?
    var settings: [String: AppSettings.Value]?
    var repositories: [Repository] = []
    var extensions: [Extension] = []

    /// Uses a tag that is already there instead of adding a second one with the same name.
    func usingTags(_ existing: [(id: String, name: String)]) -> Backup {
        let ids = Set(existing.map(\.id))
        let byName = Dictionary(existing.map { ($0.name.lowercased(), $0.id) }, uniquingKeysWith: { a, _ in a })
        var changed: [String: String] = [:]
        for category in categories where !ids.contains(category.id) { changed[category.id] = byName[category.name.lowercased()] }
        guard !changed.isEmpty else { return self }
        func current(_ list: [String]) -> [String] { Array(Set(list.map { changed[$0] ?? $0 })) }
        var result = self
        result.categories.removeAll { changed[$0.id] != nil }
        result.entries = entries.map { var entry = $0; entry.categoryIds = current(entry.categoryIds); return entry }
        result.favorites = favorites?.map { var favorite = $0; favorite.categoryIds = current(favorite.categoryIds); return favorite }
        return result
    }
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
    /// The library, shelves and reading progress in a context, as backup records. Runs on whichever thread owns the context.
    nonisolated static func libraryBackup(_ context: ModelContext) -> Backup {
        var backup = Backup()
        backup.entries = ((try? context.fetch(FetchDescriptor<LibraryEntry>())) ?? []).map {
            .init(key: $0.key, sourceId: $0.sourceId, mangaId: $0.mangaId, title: $0.title, coverURLString: $0.coverURLString,
                  mangaData: $0.mangaData, addedAt: $0.addedAt, lastReadAt: $0.lastReadAt, categoryIds: $0.categoryIds,
                  lastChapterCount: $0.lastChapterCount, unreadCount: $0.unreadCount, lastCheckedAt: $0.lastCheckedAt,
                  customTitle: $0.customTitle)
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
        backup.favorites = ((try? context.fetch(FetchDescriptor<FavoriteChapter>())) ?? []).map {
            .init(key: $0.key, mangaKey: $0.mangaKey, sourceId: $0.sourceId, chapterId: $0.chapterId,
                  mangaTitle: $0.mangaTitle, chapterTitle: $0.chapterTitle, coverURLString: $0.coverURLString,
                  mangaData: $0.mangaData, chapterData: $0.chapterData, categoryIds: $0.categoryIds, addedAt: $0.addedAt,
                  coverData: $0.coverData)
        }
        backup.titles = ((try? context.fetch(FetchDescriptor<TitleSettings>())) ?? []).map {
            .init(key: $0.key, sourceId: $0.sourceId, mangaData: $0.mangaData, readingMode: $0.readingMode, language: $0.language,
                  unreadOnly: $0.unreadOnly, downloadedOnly: $0.downloadedOnly, oldestFirst: $0.oldestFirst,
                  hiddenGroups: $0.hiddenGroups, autoDownload: $0.autoDownload)
        }
        backup.days = ((try? context.fetch(FetchDescriptor<ReadingDay>())) ?? []).map {
            .init(day: $0.day, pages: $0.pages, chapters: $0.chapters, seconds: $0.seconds)
        }
        return backup
    }

    /// Makes a backup file. With a password the file is encrypted; without one it is plain JSON.
    static func make(context: ModelContext, manager: SourceManager, password: String = "") throws -> Data {
        var backup = libraryBackup(context)
        backup.settings = AppSettings.snapshot()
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
        var favorites = 0
        var settings = 0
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
                if entry.customTitle == nil { entry.customTitle = item.customTitle }
                if let read = item.lastReadAt, read > (entry.lastReadAt ?? .distantPast) { entry.lastReadAt = read }
                continue
            }
            context.insert(LibraryEntry(record: item))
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
            context.insert(ChapterProgress(record: item))
            result.progress += 1
        }

        let existingFavorites = Dictionary(((try? context.fetch(FetchDescriptor<FavoriteChapter>())) ?? []).map { ($0.key, $0) },
                                           uniquingKeysWith: { a, _ in a })
        for item in backup.favorites ?? [] {
            if let favorite = existingFavorites[item.key] {
                favorite.categoryIds = Array(Set(favorite.categoryIds + item.categoryIds))
                if favorite.coverData == nil { favorite.coverData = item.coverData }
                continue
            }
            context.insert(FavoriteChapter(record: item))
            result.favorites += 1
        }

        let existingTitles = Set(((try? context.fetch(FetchDescriptor<TitleSettings>())) ?? []).map(\.key))
        for item in backup.titles ?? [] where !existingTitles.contains(item.key) { context.insert(TitleSettings(record: item)) }

        let existingDays = Dictionary(((try? context.fetch(FetchDescriptor<ReadingDay>())) ?? []).map { ($0.day, $0) },
                                      uniquingKeysWith: { a, _ in a })
        for item in backup.days ?? [] {
            guard let day = existingDays[item.day] else {
                context.insert(ReadingDay(record: item))
                continue
            }
            // The larger count, not the sum: a backup restored on the same phone holds the same reading.
            day.pages = max(day.pages, item.pages)
            day.chapters = max(day.chapters, item.chapters)
            day.seconds = max(day.seconds, item.seconds)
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
        let tags = ((try? context.fetch(FetchDescriptor<LibraryCategory>())) ?? []).map { (id: $0.id, name: $0.name) }
        var result = merge(backup.usingTags(tags), into: context)
        // Titles that were here already may have chapters marked as read now.
        LibraryUpdater.recount(context: context)
        if let settings = backup.settings {
            result.settings = AppSettings.apply(settings)
            CoverSettings.shared.reload()
        }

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
                  item.kind != SourceKind.builtin.rawValue else { continue }
            guard let ext = manager.available.first(where: { $0.sourceId == item.sourceId && $0.kind.rawValue == item.kind }) else {
                result.failures.append("\(item.sourceId): not found in its repository")
                continue
            }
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
