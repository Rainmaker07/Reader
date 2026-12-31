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

    /// The unread chapters, each chapter once: when several groups made one, reading any of them counts, and only
    /// one of the others is listed. The order is kept.
    func unread(_ read: Set<String>) -> [Chapter] {
        var numbered: [Double: [Chapter]] = [:]
        var often: [String: Int] = [:]
        for chapter in self {
            often[chapter.group, default: 0] += 1
            if let number = chapter.number { numbered[number, default: []].append(chapter) }
        }
        // Volumes only tell chapters apart where two are stated: a group may leave them out.
        let copies = numbered.values.flatMap { (list: [Chapter]) -> [[Chapter]] in
            Set(list.compactMap(\.volume)).count < 2 ? [list] : [[Chapter]](Dictionary(grouping: list, by: \.volume).values)
        }
        var wanted: Set<String> = []
        for list in copies {
            // Parts of one chapter share its number within a group, so the group with the most says how many there are.
            let groups = Dictionary(grouping: list, by: \.group)
            guard let best = groups.max(by: { ($0.value.count, often[$0.key] ?? 0, $1.key) < ($1.value.count, often[$1.key] ?? 0, $0.key) }) else { continue }
            let left = best.value.count - list.filter { read.contains($0.id) }.count
            if left > 0 { wanted.formUnion(best.value.filter { !read.contains($0.id) }.suffix(left).map(\.id)) }
        }
        return filter { $0.number == nil ? !read.contains($0.id) : wanted.contains($0.id) }
    }

    /// The chapter after (`step` -1, the list is newest first) or before (+1) the one at `index`, passing over other
    /// groups' copies of it and keeping to its group where the next chapter has one.
    func neighbour(of index: Int, step: Int) -> Chapter? {
        let current = self[index]
        var next = index + step
        while indices.contains(next), self[next].isCopy(of: current) { next += step }
        guard indices.contains(next) else { return nil }
        let found = self[next]
        if found.group == current.group { return found }
        var other = next + step
        while indices.contains(other), self[other].isCopy(of: found) {
            if self[other].group == current.group { return self[other] }
            other += step
        }
        return found
    }

    /// The most recently read unfinished chapter, else the first unread one after it, else the oldest unread one.
    /// The list is newest first.
    func toContinue(from progress: [ChapterProgress]) -> (chapter: Chapter, page: Int)? {
        let map = Dictionary(progress.map { ($0.chapterId, $0) }, uniquingKeysWith: { a, b in a.updatedAt > b.updatedAt ? a : b })
        let done = Set(map.values.filter(\.completed).map(\.chapterId))
        let left = Set(unread(done).map(\.id))
        /// The unread copy to show for a chapter: the one by `group` if it has one.
        func pick(_ chapter: Chapter, group: String) -> (chapter: Chapter, page: Int) {
            let own = first { $0.group == group && $0.isCopy(of: chapter) && map[$0.id]?.completed != true }
            let chosen = chapter.group == group ? chapter : own ?? chapter
            return (chosen, map[chosen.id]?.page ?? 0)
        }
        let ids = Set(map.keys)
        if let index = indices.filter({ ids.contains(self[$0].id) })
            .max(by: { (map[self[$0].id]?.updatedAt ?? .distantPast) < (map[self[$1].id]?.updatedAt ?? .distantPast) }) {
            let chapter = self[index]
            if map[chapter.id]?.completed != true { return (chapter, map[chapter.id]?.page ?? 0) }
            if let next = self[..<index].last(where: { left.contains($0.id) }) { return pick(next, group: chapter.group) }
        }
        if let oldest = last(where: { left.contains($0.id) }) { return (oldest, map[oldest.id]?.page ?? 0) }
        return last.map { ($0, 0) }
    }
}

extension Chapter {
    /// The same chapter by another group. A volume that only one of them states doesn't tell them apart.
    func isCopy(of other: Chapter) -> Bool {
        guard let number, number == other.number, group != other.group else { return false }
        return volume == other.volume || volume == nil || other.volume == nil
    }
}
