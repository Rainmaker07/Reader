import SwiftData
import SwiftUI

struct MangaDetailView: View {
    @Environment(\.modelContext) private var context
    @Environment(SourceManager.self) private var manager
    @Query private var libraryMatches: [LibraryEntry]
    @State private var taggingEntry: LibraryEntry?
    @Query private var progress: [ChapterProgress]

    @State private var manga: Manga
    @State private var chapters: [Chapter] = []
    @State private var loading = true
    @State private var error: String?
    @State private var expanded = false
    @State private var session: ReaderSession?
    @State private var ascending = false
    @State private var offline = false
    @State private var loaded = false

    init(manga: Manga) {
        _manga = State(initialValue: manga)
        let key = manga.key
        _libraryMatches = Query(filter: #Predicate<LibraryEntry> { $0.key == key })
        _progress = Query(filter: #Predicate<ChapterProgress> { $0.mangaKey == key })
    }

    private var source: (any MangaSource)? { manager.source(id: manga.sourceId) }
    private var libraryEntry: LibraryEntry? { libraryMatches.first }
    private var progressByChapter: [String: ChapterProgress] {
        Dictionary(progress.map { ($0.chapterId, $0) }, uniquingKeysWith: { a, b in a.updatedAt > b.updatedAt ? a : b })
    }

    private var sortedChapters: [Chapter] { ascending ? chapters.reversed() : chapters }

    /// Most recently read unfinished chapter, else the oldest unread one.
    private var continueTarget: (chapter: Chapter, page: Int)? {
        let map = progressByChapter
        if let last = progress.max(by: { $0.updatedAt < $1.updatedAt }),
           let chapter = chapters.first(where: { $0.id == last.chapterId }) {
            if !last.completed { return (chapter, last.page) }
            // Finished: on to the next one after it that isn't.
            if let index = chapters.firstIndex(where: { $0.id == chapter.id }),
               let next = chapters[..<index].last(where: { map[$0.id]?.completed != true }) {
                return (next, map[next.id]?.page ?? 0)
            }
        }
        if let firstUnread = chapters.last(where: { map[$0.id]?.completed != true }) { return (firstUnread, map[firstUnread.id]?.page ?? 0) }
        return chapters.last.map { ($0, 0) }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                header
                actions
                if let summary = manga.summary, !summary.isEmpty {
                    summaryView(summary)
                }
                if !manga.tags.isEmpty {
                    TagFlow(tags: manga.tags)
                        .padding(.horizontal)
                }
                chapterList
            }
            .padding(.bottom, 40)
        }
        .background(alignment: .top) { backdrop }
        .navigationTitle(manga.title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                if manga.sourceId != LocalSource.sourceId, !chapters.isEmpty {
                    downloadMenu
                }
            }
            ToolbarItem(placement: .topBarTrailing) {
                if let entry = libraryEntry {
                    Button("Tags", systemImage: "tag") { taggingEntry = entry }
                }
            }
            ToolbarItem(placement: .topBarTrailing) {
                if let url = manga.url {
                    ShareLink(item: url)
                }
            }
        }
        // In its own task: the pull gesture's task can be cancelled when the screen redraws.
        .refreshable { await Task { await load() }.value }
        .task { if !loaded { await load() } }
        .fullScreenCover(item: $session) { session in
            ReaderView(session: session)
        }
        .sheet(item: $taggingEntry) { entry in
            EntryTagsSheet(entry: entry)
        }
    }

    // MARK: Sections

    private var backdrop: some View {
        RemoteImage(url: manga.coverURL, sourceId: manga.sourceId)
            .frame(height: 380)
            .blur(radius: 40, opaque: true)
            .overlay(LinearGradient(colors: [.clear, Color(.systemBackground)], startPoint: .top, endPoint: .bottom))
            .opacity(0.65)
            .clipped()
            .ignoresSafeArea()
    }

    private var header: some View {
        HStack(alignment: .bottom, spacing: 16) {
            CoverCard(title: "", coverURL: manga.coverURL, sourceId: manga.sourceId)
                .frame(width: 128)
            VStack(alignment: .leading, spacing: 6) {
                Text(manga.title)
                    .font(.title2.bold())
                    .lineLimit(4)
                if let author = manga.author {
                    Text(author).font(.subheadline).foregroundStyle(.secondary)
                }
                HStack(spacing: 8) {
                    if manga.status != .unknown {
                        Label(manga.status.label, systemImage: manga.status == .completed ? "checkmark.seal.fill" : "clock.fill")
                    }
                    if let name = source?.info.name {
                        Label(name, systemImage: "square.stack.3d.up.fill")
                    }
                }
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)
                .labelStyle(.titleAndIcon)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal)
        .padding(.top, 12)
    }

    private var actions: some View {
        GlassEffectContainer(spacing: 12) {
            HStack(spacing: 12) {
                Button {
                    toggleLibrary()
                } label: {
                    Label(libraryEntry == nil ? "Add to Library" : "In Library",
                          systemImage: libraryEntry == nil ? "plus" : "checkmark")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.glass)

                Button {
                    if let target = continueTarget {
                        session = ReaderSession(manga: manga, chapters: chapters, chapter: target.chapter, startPage: target.page)
                    }
                } label: {
                    Label(progress.isEmpty ? "Start Reading" : "Continue", systemImage: "book.fill")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.glassProminent)
                .disabled(chapters.isEmpty)
            }
            .controlSize(.large)
            .font(.subheadline.weight(.semibold))
        }
        .padding(.horizontal)
    }

    private func summaryView(_ summary: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(summary)
                .font(.callout)
                .foregroundStyle(.secondary)
                .lineLimit(expanded ? nil : 4)
            Button(expanded ? "Less" : "More") {
                withAnimation(.snappy) { expanded.toggle() }
            }
            .font(.callout.weight(.semibold))
        }
        .padding(.horizontal)
    }

    private var unreadChapters: [Chapter] {
        let map = progressByChapter
        return chapters.filter { map[$0.id]?.completed != true }
    }

    private var downloadMenu: some View {
        let downloads = DownloadManager.shared
        // Chapters are listed newest first, so the oldest unread chapters are at the end.
        let oldestUnread = Array(unreadChapters.reversed())
        return Menu {
            Button("Next Chapter", systemImage: "arrow.down.circle") {
                downloads.download(Array(oldestUnread.prefix(1)), of: manga)
            }
            Button("Next 5 Chapters", systemImage: "arrow.down.circle") {
                downloads.download(Array(oldestUnread.prefix(5)), of: manga)
            }
            Button("Next 10 Chapters", systemImage: "arrow.down.circle") {
                downloads.download(Array(oldestUnread.prefix(10)), of: manga)
            }
            Button("All Unread", systemImage: "arrow.down.circle.fill") {
                downloads.download(oldestUnread, of: manga)
            }
            Button("All Chapters", systemImage: "arrow.down.to.line") {
                downloads.download(Array(chapters.reversed()), of: manga)
            }
            if !downloads.downloads(for: manga.key).isEmpty {
                Divider()
                Button("Delete Downloads", systemImage: "trash", role: .destructive) {
                    downloads.delete(mangaKey: manga.key)
                }
            }
        } label: {
            Image(systemName: "arrow.down.circle")
        }
    }

    private var chapterList: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(chapters.isEmpty ? "Chapters" : "\(chapters.count) Chapters")
                    .font(.title3.bold())
                Spacer()
                Button {
                    withAnimation(.snappy) { ascending.toggle() }
                } label: {
                    Image(systemName: ascending ? "arrow.up" : "arrow.down")
                }
                .buttonStyle(.glass)
                .buttonBorderShape(.circle)
            }
            .padding(.horizontal)
            .padding(.bottom, 8)

            if offline {
                Label("Offline. Showing saved chapters. Downloaded chapters can still be read.", systemImage: "wifi.slash")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal)
                    .padding(.bottom, 8)
            }

            if loading && chapters.isEmpty {
                ProgressView().frame(maxWidth: .infinity).padding(40)
            } else if let error, chapters.isEmpty {
                ContentUnavailableView {
                    Label("Couldn't Load Chapters", systemImage: "exclamationmark.triangle")
                } description: {
                    Text(error)
                } actions: {
                    Button("Try Again") { Task { await load() } }.buttonStyle(.glass)
                }
            } else {
                let map = progressByChapter
                LazyVStack(spacing: 0) {
                    ForEach(sortedChapters) { chapter in
                        chapterRow(chapter, progress: map[chapter.id])
                        Divider().padding(.leading)
                    }
                }
            }
        }
    }

    private func chapterRow(_ chapter: Chapter, progress: ChapterProgress?) -> some View {
        HStack(spacing: 0) {
            chapterButton(chapter, progress: progress)
            DownloadStateButton(manga: manga, chapter: chapter)
                .font(.title3)
                .padding(.trailing)
        }
        .contextMenu { chapterMenu(chapter, progress: progress) }
    }

    private func chapterButton(_ chapter: Chapter, progress: ChapterProgress?) -> some View {
        Button {
            session = ReaderSession(manga: manga, chapters: chapters, chapter: chapter,
                                    startPage: progress?.completed == false ? progress?.page ?? 0 : 0)
        } label: {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(chapter.displayTitle)
                        .font(.body.weight(.medium))
                        .foregroundStyle(progress?.completed == true ? .secondary : .primary)
                        .lineLimit(2)
                    HStack(spacing: 6) {
                        if let date = chapter.date {
                            Text(date, format: .dateTime.day().month().year())
                        }
                        if let group = chapter.scanlator {
                            Text("· \(group)").lineLimit(1)
                        }
                        if let p = progress, !p.completed, p.pageCount > 0 {
                            Text("· Page \(p.page + 1) of \(p.pageCount)").foregroundStyle(.tint)
                        }
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
                Spacer()
                if progress?.completed == true {
                    Image(systemName: "checkmark.circle.fill").foregroundStyle(.secondary)
                }
            }
            .padding(.leading)
            .padding(.trailing, 8)
            .padding(.vertical, 12)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder
    private func chapterMenu(_ chapter: Chapter, progress: ChapterProgress?) -> some View {
        Group {
            if progress?.completed == true {
                Button("Mark as Unread", systemImage: "circle") { setRead(false, chapters: [chapter]) }
            } else {
                Button("Mark as Read", systemImage: "checkmark.circle") { setRead(true, chapters: [chapter]) }
            }
            if manga.sourceId != LocalSource.sourceId {
                if DownloadManager.shared.isDownloaded(manga, chapter) {
                    Button("Delete Download", systemImage: "trash", role: .destructive) {
                        DownloadManager.shared.delete(DownloadManager.id(manga: manga, chapter: chapter))
                    }
                } else {
                    Button("Download", systemImage: "arrow.down.circle") {
                        DownloadManager.shared.download([chapter], of: manga)
                    }
                }
            }
            if let index = chapters.firstIndex(of: chapter) {
                Button("Mark Previous as Read", systemImage: "checkmark.circle.badge.questionmark") {
                    setRead(true, chapters: Array(chapters[index...]))
                }
            }
        }
    }

    // MARK: Actions

    private func load() async {
        // The list from last time shows straight away while a fresh one loads.
        if chapters.isEmpty, let saved = ChapterCache.load(for: manga.key) { chapters = saved }
        loading = true
        error = nil
        guard let source = await manager.loadedSource(id: manga.sourceId) else {
            // Source missing (or uninstalled): fall back to what is saved on the device.
            showOffline(reason: "The source for this title is not installed.")
            loading = false
            return
        }
        let key = manga.key
        async let detailsTask = source.mangaDetails(manga)
        async let chaptersTask = source.chapters(for: manga)
        do {
            let details = try await detailsTask
            guard !Task.isCancelled else { return }
            if details != manga { manga = details }
            libraryEntry?.update(with: details)
        } catch {
            guard !Task.isCancelled else { return }
            self.error = error.localizedDescription
        }
        do {
            let fresh = try await chaptersTask
            guard !Task.isCancelled else { return }
            if fresh != chapters { chapters = fresh }
            offline = false
            error = nil
            loaded = true
            Task.detached(priority: .utility) { ChapterCache.save(fresh, for: key) }
            if let entry = libraryEntry {
                let readIds = Set(progress.filter(\.completed).map(\.chapterId))
                entry.unreadCount = fresh.filter { !readIds.contains($0.id) }.count
                entry.lastChapterCount = fresh.count
            }
        } catch {
            // Left before the answer came: that isn't the same as being offline.
            guard !Task.isCancelled else { return }
            showOffline(reason: error.localizedDescription)
        }
        loading = false
    }

    /// Shows the last known chapter list, plus anything downloaded, when the source can't be reached.
    private func showOffline(reason: String) {
        var known = ChapterCache.load(for: manga.key) ?? []
        let downloaded = DownloadManager.shared.downloads(for: manga.key).compactMap(\.chapter)
        for chapter in downloaded where !known.contains(where: { $0.id == chapter.id }) { known.append(chapter) }
        if known.isEmpty {
            error = reason
        } else {
            if chapters.isEmpty { chapters = known }
            offline = true
            error = nil
        }
    }

    private func toggleLibrary() {
        if let entry = libraryEntry {
            CoverStore.remove(entry.key)
            context.delete(entry)
        } else {
            let entry = LibraryEntry(manga: manga)
            let readIds = Set(progress.filter(\.completed).map(\.chapterId))
            entry.unreadCount = chapters.filter { !readIds.contains($0.id) }.count
            entry.lastChapterCount = chapters.count
            context.insert(entry)
            let hasTags = ((try? context.fetchCount(FetchDescriptor<LibraryCategory>())) ?? 0) > 0
            if hasTags { taggingEntry = entry }
        }
    }

    private func setRead(_ read: Bool, chapters targets: [Chapter]) {
        let map = progressByChapter
        let mangaData = try? JSONEncoder().encode(manga)
        for chapter in targets {
            let record = map[chapter.id] ?? {
                let p = ChapterProgress(manga: manga, chapter: chapter, mangaData: mangaData)
                context.insert(p)
                return p
            }()
            record.completed = read
            if !read { record.page = 0 }
        }
        if let entry = libraryEntry {
            let readIds = Set(progress.filter(\.completed).map(\.chapterId)).union(read ? targets.map(\.id) : [])
                .subtracting(read ? [] : targets.map(\.id))
            entry.unreadCount = chapters.filter { !readIds.contains($0.id) }.count
        }
    }
}
