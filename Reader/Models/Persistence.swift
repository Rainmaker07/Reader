import Foundation
import SwiftData

/// Something that can have tags.
protocol Taggable: AnyObject {
    /// Ids of the `LibraryCategory` rows it belongs to.
    var categoryIds: [String] { get set }
    var displayTitle: String { get }
}

extension LibraryEntry: Taggable {}
extension FavoriteChapter: Taggable {}

/// A title saved to the library.
@Model
final class LibraryEntry {
    @Attribute(.unique) var key: String
    var sourceId: String
    var mangaId: String
    var title: String
    var coverURLString: String?
    var mangaData: Data?
    var addedAt: Date
    var lastReadAt: Date?
    var lastChapterCount: Int = 0
    var unreadCount: Int = 0
    /// Ids of the `LibraryCategory` rows this title belongs to.
    var categoryIds: [String] = []
    var lastCheckedAt: Date?
    /// The name given in the library. Kept apart from `title`, which follows the source.
    var customTitle: String?

    /// What the library calls this title.
    var displayTitle: String { customTitle ?? title }

    /// An empty name, or the source's own, goes back to following the source.
    func rename(to name: String) {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        customTitle = name.isEmpty || name == title ? nil : name
    }

    init(manga: Manga) {
        key = manga.key
        sourceId = manga.sourceId
        mangaId = manga.id
        title = manga.title
        coverURLString = manga.coverURL?.absoluteString
        mangaData = try? JSONEncoder().encode(manga)
        addedAt = .now
    }

    /// Rebuilds a saved entry without decoding and re-encoding its details.
    init(record: Backup.Entry) {
        key = record.key
        sourceId = record.sourceId
        mangaId = record.mangaId
        title = record.title
        coverURLString = record.coverURLString
        mangaData = record.mangaData
        addedAt = record.addedAt
        lastReadAt = record.lastReadAt
        lastChapterCount = record.lastChapterCount
        unreadCount = record.unreadCount
        categoryIds = record.categoryIds
        lastCheckedAt = record.lastCheckedAt
        customTitle = record.customTitle
    }

    var manga: Manga {
        if let mangaData, let decoded = MangaCoder.decode(mangaData) { return decoded }
        return Manga(sourceId: sourceId, id: mangaId, title: title, coverURL: coverURLString.flatMap(URL.init(string:)))
    }

    /// Only writes what changed: every write saves the database and redraws the library.
    func update(with manga: Manga) {
        guard mangaData == nil || manga != self.manga || title != manga.title else { return }
        title = manga.title
        coverURLString = manga.coverURL?.absoluteString
        mangaData = try? JSONEncoder().encode(manga)
    }
}

/// Reading position for one chapter. Also powers the History tab.
@Model
final class ChapterProgress {
    @Attribute(.unique) var key: String
    var mangaKey: String
    var sourceId: String
    var mangaId: String
    var chapterId: String
    var mangaTitle: String
    var chapterTitle: String
    var coverURLString: String?
    var mangaData: Data?
    var chapterData: Data?
    var page: Int
    var pageCount: Int
    var completed: Bool
    var updatedAt: Date

    /// `mangaData` can be passed in when many records of one title are made, so it is encoded only once.
    init(manga: Manga, chapter: Chapter, mangaData encoded: Data? = nil) {
        key = "\(manga.key)|\(chapter.id)"
        mangaKey = manga.key
        sourceId = manga.sourceId
        mangaId = manga.id
        chapterId = chapter.id
        mangaTitle = manga.title
        chapterTitle = chapter.displayTitle
        coverURLString = manga.coverURL?.absoluteString
        mangaData = encoded ?? Self.encoded(manga)
        chapterData = try? JSONEncoder().encode(chapter)
        page = 0
        pageCount = 0
        completed = false
        updatedAt = .now
    }

    /// Rebuilds a saved record without decoding and re-encoding its details.
    init(record: Backup.Progress) {
        key = record.key
        mangaKey = record.mangaKey
        sourceId = record.sourceId
        mangaId = record.mangaId
        chapterId = record.chapterId
        mangaTitle = record.mangaTitle
        chapterTitle = record.chapterTitle
        coverURLString = record.coverURLString
        mangaData = record.mangaData
        chapterData = record.chapterData
        page = record.page
        pageCount = record.pageCount
        completed = record.completed
        updatedAt = record.updatedAt
    }

    /// The title without its description, which every chapter read would otherwise store again.
    static func encoded(_ manga: Manga) -> Data? {
        var slim = manga
        slim.summary = nil
        return try? JSONEncoder().encode(slim)
    }

    var manga: Manga? { mangaData.flatMap { MangaCoder.decode($0) } }
    var chapter: Chapter? { chapterData.flatMap { try? JSONDecoder().decode(Chapter.self, from: $0) } }
}

/// A chapter marked as a favorite. It holds what is needed to open it, whether or not its title is in the library.
@Model
final class FavoriteChapter {
    /// The same key as the chapter's `ChapterProgress`.
    @Attribute(.unique) var key: String
    var mangaKey: String
    var sourceId: String
    var chapterId: String
    var mangaTitle: String
    var chapterTitle: String
    var coverURLString: String?
    var mangaData: Data?
    var chapterData: Data?
    /// Ids of the `LibraryCategory` rows this chapter belongs to.
    var categoryIds: [String] = []
    var addedAt: Date
    /// A part of one of its pages, chosen as its cover (JPEG). Without one the title's cover is shown.
    /// Kept in the database: a file next to it would be left behind, unencrypted, when the library is encrypted.
    var coverData: Data?

    var displayTitle: String { "\(mangaTitle) – \(chapterTitle)" }

    init(manga: Manga, chapter: Chapter) {
        key = "\(manga.key)|\(chapter.id)"
        mangaKey = manga.key
        sourceId = manga.sourceId
        chapterId = chapter.id
        mangaTitle = manga.title
        chapterTitle = chapter.displayTitle
        coverURLString = manga.coverURL?.absoluteString
        mangaData = ChapterProgress.encoded(manga)
        chapterData = try? JSONEncoder().encode(chapter)
        addedAt = .now
    }

    init(record: Backup.Favorite) {
        key = record.key
        mangaKey = record.mangaKey
        sourceId = record.sourceId
        chapterId = record.chapterId
        mangaTitle = record.mangaTitle
        chapterTitle = record.chapterTitle
        coverURLString = record.coverURLString
        mangaData = record.mangaData
        chapterData = record.chapterData
        categoryIds = record.categoryIds
        addedAt = record.addedAt
        coverData = record.coverData
    }

    var manga: Manga? { mangaData.flatMap { MangaCoder.decode($0) } }
    var chapter: Chapter? { chapterData.flatMap { try? JSONDecoder().decode(Chapter.self, from: $0) } }
}

/// A user-made tag for organising the library and favorite chapters (stored as a "category").
@Model
final class LibraryCategory {
    @Attribute(.unique) var id: String
    var name: String
    var order: Int
    var colorName: String = "indigo"

    init(name: String, order: Int, colorName: String = "indigo", id: String = UUID().uuidString) {
        self.colorName = colorName
        self.id = id
        self.name = name
        self.order = order
    }
}
