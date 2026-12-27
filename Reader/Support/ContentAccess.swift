import Foundation
import Observation

/// Tag names that mark a title as adult even when its source doesn't.
enum AdultTags {
    private static let names: Set<String> = [
        "hentai", "adult", "pornographic", "porn", "smut", "erotica", "explicit", "18+", "mature (18+)",
    ]

    static func contains(in tags: [String]) -> Bool {
        tags.contains { names.contains($0.trimmingCharacters(in: .whitespaces).lowercased()) }
    }
}

/// Decides what adult content may show.
///
/// When the app is opened with the restricted passcode, adult sources, extensions and titles are hidden
/// everywhere: Browse, search, the library, history, downloads and the extension list. Opening it with the
/// main passcode or Face ID shows everything (and the "Show 18+ Extensions" setting applies as before).
@MainActor
@Observable
final class ContentAccess {
    static let shared = ContentAccess()

    /// True from launch until the app is opened with the main passcode or Face ID, when a restricted passcode exists.
    private(set) var restricted = PasscodeStore.has(.restricted)

    func setRestricted(_ value: Bool) {
        if restricted != value { restricted = value }
    }

    /// Whether 18+ extensions are listed at all right now.
    var showsAdultSources: Bool { !restricted && UserDefaults.standard.bool(forKey: "content.showAdult") }

    func isAdultSource(_ id: String) -> Bool {
        let manager = SourceManager.shared
        if let source = manager.source(id: id) { return source.info.isNSFW }
        return manager.installed.first { $0.info.id == id }?.info.isNSFW ?? false
    }

    func isAdult(sourceId: String, manga: Manga?) -> Bool {
        if isAdultSource(sourceId) { return true }
        guard let manga else { return false }
        return manga.isNSFW || AdultTags.contains(in: manga.tags)
    }

    // MARK: Filters (always allow when not restricted)

    func allows(_ manga: Manga) -> Bool { !restricted || !isAdult(sourceId: manga.sourceId, manga: manga) }

    func allows(sourceId: String) -> Bool { !restricted || !isAdultSource(sourceId) }

    func allows(_ entry: LibraryEntry) -> Bool {
        guard restricted else { return true }
        if isAdultSource(entry.sourceId) { return false }
        return !isAdult(sourceId: entry.sourceId, manga: entry.manga)
    }

    /// The setting that keeps adult titles off the library, favorites, history and downloads screens even when everything is unlocked.
    static let hideInLibraryKey = "library.hideAdult"

    /// Whether the library screen lists this title.
    func lists(_ entry: LibraryEntry, hideAdult: Bool) -> Bool {
        guard restricted || hideAdult else { return true }
        return !isAdult(sourceId: entry.sourceId, manga: entry.manga)
    }

    /// Whether the favorites screen lists this chapter.
    func lists(_ favorite: FavoriteChapter, hideAdult: Bool) -> Bool {
        guard restricted || hideAdult else { return true }
        return !isAdult(sourceId: favorite.sourceId, manga: favorite.manga)
    }

    /// Whether the history screen lists this record.
    func lists(_ record: ChapterProgress, hideAdult: Bool) -> Bool {
        guard restricted || hideAdult else { return true }
        return !isAdult(sourceId: record.sourceId, manga: record.manga)
    }

    /// Whether the downloads screen lists this title, downloaded or waiting.
    func lists(_ manga: Manga, hideAdult: Bool) -> Bool {
        guard restricted || hideAdult else { return true }
        return !isAdult(sourceId: manga.sourceId, manga: manga)
    }

    func lists(_ record: DownloadManager.Record, hideAdult: Bool) -> Bool {
        guard restricted || hideAdult else { return true }
        return !isAdult(sourceId: record.sourceId, manga: record.manga)
    }

    func allows(_ record: ChapterProgress) -> Bool {
        guard restricted else { return true }
        return !isAdult(sourceId: record.sourceId, manga: record.manga)
    }

    func allows(_ record: DownloadManager.Record) -> Bool {
        guard restricted else { return true }
        return !isAdult(sourceId: record.sourceId, manga: record.manga)
    }

    func allows(sourceInfo info: SourceInfo) -> Bool { !restricted || !info.isNSFW }
}
