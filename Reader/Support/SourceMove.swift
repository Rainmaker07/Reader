import Foundation
import SwiftData

/// Moves a library title to another source, with its tags, name, reading progress and favorite chapters.
@MainActor
enum SourceMove {
    struct Place: Sendable {
        var id: String
        var number: Double?
        var volume: Double?
        var title: String?

        init(id: String, number: Double?, volume: Double? = nil, title: String? = nil) {
            (self.id, self.number, self.volume, self.title) = (id, number, volume, title)
        }

        init(_ chapter: Chapter) { self.init(id: chapter.id, number: chapter.number, volume: chapter.volume, title: chapter.title) }
    }

    /// The same chapters in the other source's list, by their number. The volume only decides between several with
    /// one number, as many sites don't give it. Chapters without a number go by their name.
    nonisolated static func match(_ old: [Place], to new: [Chapter]) -> [String: [Chapter]] {
        let numbered = Dictionary(grouping: new.filter { $0.number != nil }, by: { $0.number! })
        let named = Dictionary(grouping: new.filter { $0.number == nil && !($0.title ?? "").isEmpty }, by: { $0.title!.lowercased() })
        var result: [String: [Chapter]] = [:]
        for place in old {
            var found: [Chapter]
            if let number = place.number { found = numbered[number] ?? [] } else { found = named[(place.title ?? "").lowercased()] ?? [] }
            if let volume = place.volume {
                let same = found.filter { $0.volume == volume }
                // The same number in a volume that is known to be another one is another chapter.
                found = same.isEmpty ? found.filter { $0.volume == nil } : same
            }
            if !found.isEmpty { result[place.id] = found }
        }
        return result
    }

    struct Plan {
        var progress: [ChapterProgress]
        var favorites: [FavoriteChapter]
        var matches: [String: [Chapter]]
        var movable: Int { progress.filter { matches[$0.chapterId] != nil }.count }
    }

    static func plan(for key: String, to chapters: [Chapter], context: ModelContext) -> Plan {
        let progress = (try? context.fetch(FetchDescriptor<ChapterProgress>(predicate: #Predicate { $0.mangaKey == key }))) ?? []
        let favorites = (try? context.fetch(FetchDescriptor<FavoriteChapter>(predicate: #Predicate { $0.mangaKey == key }))) ?? []
        func place(_ id: String, _ chapter: Chapter?) -> Place { chapter.map(Place.init) ?? Place(id: id, number: nil) }
        let old = progress.map { place($0.chapterId, $0.chapter) } + favorites.map { place($0.chapterId, $0.chapter) }
        return Plan(progress: progress, favorites: favorites, matches: match(old, to: chapters))
    }

    /// Progress and favorites whose chapter the other source doesn't have stay with the old one, so nothing is lost.
    static func move(_ entry: LibraryEntry, to manga: Manga, chapters: [Chapter], plan: Plan, context: ModelContext) {
        let oldKey = entry.key, newKey = manga.key
        guard oldKey != newKey else { return }
        let data = ChapterProgress.encoded(manga)

        let known = (try? context.fetch(FetchDescriptor<ChapterProgress>(predicate: #Predicate { $0.mangaKey == newKey }))) ?? []
        var there = Dictionary(known.map { ($0.key, $0) }, uniquingKeysWith: { a, _ in a })
        for record in plan.progress {
            guard let targets = plan.matches[record.chapterId] else { continue }
            for chapter in targets {
                let new = there["\(newKey)|\(chapter.id)"] ?? {
                    let made = ChapterProgress(manga: manga, chapter: chapter, mangaData: data)
                    made.updatedAt = .distantPast
                    context.insert(made)
                    there[made.key] = made
                    return made
                }()
                // Read further in either place counts.
                let further = record.completed || (!new.completed && record.updatedAt > new.updatedAt)
                if further { (new.page, new.pageCount, new.completed) = (record.page, record.pageCount, record.completed) }
                new.updatedAt = max(new.updatedAt, record.updatedAt)
            }
            context.delete(record)
        }

        let kept = (try? context.fetch(FetchDescriptor<FavoriteChapter>(predicate: #Predicate { $0.mangaKey == newKey }))) ?? []
        var favorites = Dictionary(kept.map { ($0.key, $0) }, uniquingKeysWith: { a, _ in a })
        for favorite in plan.favorites {
            // One is enough: several are the same chapter by other groups.
            guard let chapter = plan.matches[favorite.chapterId]?.first else { continue }
            let key = "\(newKey)|\(chapter.id)"
            let new = favorites[key] ?? {
                let made = FavoriteChapter(manga: manga, chapter: chapter)
                made.addedAt = favorite.addedAt
                context.insert(made)
                favorites[key] = made
                return made
            }()
            new.categoryIds = Array(Set(new.categoryIds + favorite.categoryIds))
            if new.coverData == nil { new.coverData = favorite.coverData }
            context.delete(favorite)
        }

        if let settings = TitleSettings.find(oldKey, in: context) {
            TitleSettings.edit(manga, in: context) {
                $0.mode = settings.mode
                $0.autoDownload = settings.autoDownload
                $0.oldestFirst = settings.oldestFirst
                $0.language = settings.language
            }
            context.delete(settings)
        }

        let existing = try? context.fetch(FetchDescriptor<LibraryEntry>(predicate: #Predicate { $0.key == newKey })).first
        let target = existing ?? {
            let made = LibraryEntry(manga: manga)
            made.addedAt = entry.addedAt
            context.insert(made)
            return made
        }()
        target.categoryIds = Array(Set(target.categoryIds + entry.categoryIds))
        if target.customTitle == nil { target.customTitle = entry.customTitle }
        if let read = entry.lastReadAt, read > (target.lastReadAt ?? .distantPast) { target.lastReadAt = read }
        target.lastChapterCount = chapters.count
        target.unreadCount = LibraryUpdater.unread(chapters, read: Set(there.values.filter(\.completed).map(\.chapterId)))
        ChapterCache.save(chapters, for: newKey)
        CoverStore.remove(oldKey)
        context.delete(entry)
        try? context.save()
    }
}
