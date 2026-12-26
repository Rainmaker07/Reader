import Foundation

/// Finds a chapter's pages: downloaded ones first, else from its source.
@MainActor
enum ChapterPages {
    static func load(manga: Manga, chapter: Chapter, manager: SourceManager) async throws -> (pages: [Page], headers: [String: String]) {
        if let local = DownloadManager.shared.localPages(mangaKey: manga.key, chapterId: chapter.id) { return (local, [:]) }
        guard let source = await manager.loadedSource(id: manga.sourceId) else { throw SourceError("Source not installed.") }
        let pages = try await source.pages(for: manga, chapter: chapter)
        guard case .remote(let url, _)? = pages.first else { return (pages, [:]) }
        return (pages, await source.imageHeaders(for: url))
    }

    /// The title's saved chapter list (without the hidden groups) around a chapter, so the reader can go on from it. Just the chapter if there is none.
    static func place(_ chapter: Chapter, mangaKey: String, hidden: [String] = []) async -> (chapters: [Chapter], chapter: Chapter) {
        let list = await Task.detached(priority: .userInitiated) { ChapterCache.load(for: mangaKey) }.value ?? []
        guard let current = list.first(where: { $0.id == chapter.id }) else { return ([chapter], chapter) }
        return (hidden.isEmpty ? list : list.filter { $0.id == chapter.id || !hidden.contains($0.group) }, current)
    }
}
