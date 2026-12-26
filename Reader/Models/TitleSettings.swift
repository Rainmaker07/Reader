import Foundation
import SwiftData

/// What was chosen for one title: how it reads and which of its chapters are listed.
/// Kept in the library, not in the app's preferences, so it is encrypted along with it.
@Model
final class TitleSettings {
    @Attribute(.unique) var key: String
    var sourceId: String
    /// The title's details, which tell whether it belongs to the restricted part of the library.
    var mangaData: Data?
    /// Nil follows the general settings.
    var readingMode: String?
    /// The language its pages are translated from (`PageLanguage`).
    var language: String?
    var unreadOnly: Bool = false
    var downloadedOnly: Bool = false
    var oldestFirst: Bool = false
    /// Groups whose chapters are left out. An empty name stands for chapters without a group.
    var hiddenGroups: [String] = []
    /// Nil follows the general setting.
    var autoDownload: Bool?

    init(manga: Manga) {
        key = manga.key
        sourceId = manga.sourceId
        mangaData = ChapterProgress.encoded(manga)
    }

    init(record: Backup.Title) {
        key = record.key
        sourceId = record.sourceId
        mangaData = record.mangaData
        apply(record)
    }

    func apply(_ record: Backup.Title) {
        readingMode = record.readingMode
        language = record.language
        unreadOnly = record.unreadOnly
        downloadedOnly = record.downloadedOnly
        oldestFirst = record.oldestFirst
        hiddenGroups = record.hiddenGroups
        autoDownload = record.autoDownload
    }

    var mode: ReadingMode? {
        get { readingMode.flatMap(ReadingMode.init(rawValue:)) }
        set { readingMode = newValue?.rawValue }
    }

    var pageLanguage: PageLanguage? {
        get { language.flatMap(PageLanguage.init(rawValue:)) }
        set { language = newValue?.rawValue }
    }

    var isFiltering: Bool { unreadOnly || downloadedOnly || !hiddenGroups.isEmpty }

    @MainActor
    static func find(_ key: String, in context: ModelContext) -> TitleSettings? {
        try? context.fetch(FetchDescriptor<TitleSettings>(predicate: #Predicate { $0.key == key })).first
    }

    /// Changes a title's settings, making them first if it has none.
    @MainActor
    static func edit(_ manga: Manga, in context: ModelContext, _ change: (TitleSettings) -> Void) {
        let settings = find(manga.key, in: context) ?? {
            let new = TitleSettings(manga: manga)
            context.insert(new)
            return new
        }()
        change(settings)
    }
}

/// How much was read on one day. It holds no titles.
@Model
final class ReadingDay {
    /// `2026-01-31`, in the time zone the reading was done in.
    @Attribute(.unique) var day: String
    var pages: Int = 0
    var chapters: Int = 0
    var seconds: Int = 0

    init(day: String) { self.day = day }

    init(record: Backup.Day) {
        day = record.day
        pages = record.pages
        chapters = record.chapters
        seconds = record.seconds
    }
}

extension Chapter {
    /// The group that made it, or an empty name.
    var group: String { scanlator?.trimmingCharacters(in: .whitespaces) ?? "" }
}

extension Array where Element == Chapter {
    func without(groups: some Collection<String>) -> [Chapter] {
        groups.isEmpty ? self : filter { !groups.contains($0.group) }
    }

    /// The most recently read unfinished chapter, else the first unread one after it, else the oldest unread one.
    /// The list is newest first.
    func toContinue(from progress: [ChapterProgress]) -> (chapter: Chapter, page: Int)? {
        let map = Dictionary(progress.map { ($0.chapterId, $0) }, uniquingKeysWith: { a, b in a.updatedAt > b.updatedAt ? a : b })
        func unread(_ chapter: Chapter) -> Bool { map[chapter.id]?.completed != true }
        let ids = Set(map.keys)
        if let index = indices.filter({ ids.contains(self[$0].id) })
            .max(by: { (map[self[$0].id]?.updatedAt ?? .distantPast) < (map[self[$1].id]?.updatedAt ?? .distantPast) }) {
            let chapter = self[index]
            if unread(chapter) { return (chapter, map[chapter.id]?.page ?? 0) }
            if let next = self[..<index].last(where: unread) { return (next, map[next.id]?.page ?? 0) }
        }
        if let first = last(where: unread) { return (first, map[first.id]?.page ?? 0) }
        return last.map { ($0, 0) }
    }
}
