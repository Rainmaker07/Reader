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
        return manager.installed.first { $0.info.id == id }?.info.isNSFW ?? KnownAdultSources.contains(id)
    }

    func isAdult(sourceId: String, manga: Manga?) -> Bool {
        if isAdultSource(sourceId) { return true }
        guard let manga else { return false }
        return manga.isNSFW || AdultTags.contains(in: manga.tags)
    }

    // MARK: Filters (always allow when not restricted)

    func allows(_ item: some AdultJudged) -> Bool { !restricted || !isAdult(sourceId: item.judgedSourceId, manga: item.judgedManga) }

    func allows(sourceId: String) -> Bool { !restricted || !isAdultSource(sourceId) }

    /// The setting that keeps adult titles off the library, favorites, history and downloads screens even when everything is unlocked.
    static let hideInLibraryKey = "library.hideAdult"

    /// Whether the library, favorites, history and downloads screens list this.
    func lists(_ item: some AdultJudged, hideAdult: Bool) -> Bool {
        guard restricted || hideAdult else { return true }
        // A source known to be adult is answered without reading the title's details.
        if isAdultSource(item.judgedSourceId) { return false }
        return !isAdult(sourceId: item.judgedSourceId, manga: item.judgedManga)
    }

    func allows(sourceInfo info: SourceInfo) -> Bool { !restricted || !info.isNSFW }
}

/// Something that belongs to a title, and so may have to be hidden with it.
protocol AdultJudged {
    var judgedSourceId: String { get }
    var judgedManga: Manga? { get }
}

extension Manga: AdultJudged {
    var judgedSourceId: String { sourceId }
    var judgedManga: Manga? { self }
}

extension LibraryEntry: AdultJudged {
    var judgedSourceId: String { sourceId }
    var judgedManga: Manga? { manga }
}

extension FavoriteChapter: AdultJudged {
    var judgedSourceId: String { sourceId }
    var judgedManga: Manga? { manga }
}

extension ChapterProgress: AdultJudged {
    var judgedSourceId: String { sourceId }
    var judgedManga: Manga? { manga }
}

extension DownloadManager.Record: AdultJudged {
    var judgedSourceId: String { sourceId }
    var judgedManga: Manga? { manga }
}

/// Sources that were 18+ when installed. Their titles stay hidden after the extension is removed, which is
/// when nothing else would say that they are.
enum KnownAdultSources {
    private static let key = "content.adultSources"

    static var ids: Set<String> { Set(UserDefaults.standard.stringArray(forKey: key) ?? []) }

    /// An extension that no longer calls itself 18+ is forgotten again.
    static func note(_ info: SourceInfo) {
        var known = ids
        let changed = info.isNSFW ? known.insert(info.id).inserted : known.remove(info.id) != nil
        if changed { UserDefaults.standard.set(known.sorted(), forKey: key) }
    }

    static func contains(_ id: String) -> Bool { ids.contains(id) }
}
