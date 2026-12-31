import SwiftData
import SwiftUI

struct MangaDetailView: View {
    @Environment(\.modelContext) private var context
    @Environment(\.dismiss) private var dismiss
    @Environment(SourceManager.self) private var manager
    @Query private var libraryMatches: [LibraryEntry]
    @State private var taggingEntry: LibraryEntry?
    @Query private var progress: [ChapterProgress]
    @Query private var favorites: [FavoriteChapter]
    @Query private var titleSettings: [TitleSettings]
    @State private var taggingFavorite: FavoriteChapter?
    @State private var choosingCover: FavoriteChapter?
    @State private var viewingCover = false

    @State private var manga: Manga
    @State private var chapters: [Chapter] = []
    @State private var loading = true
    @State private var error: String?
    @State private var expanded = false
    @State private var session: ReaderSession?
    /// Why the saved list shows instead of a fresh one.
    @State private var offline: String?
    @State private var loaded = false
    /// Chapter ids ticked while several are being picked; nil otherwise.
    @State private var selection: Set<String>?
    @State private var removing = false
    /// Downloads about to be deleted, several at once, once confirmed.
    @State private var deleting: [String] = []
    @State private var unfavoriting: FavoriteChapter?
    @State private var moving = false

    init(manga: Manga) {
        _manga = State(initialValue: manga)
        let key = manga.key
        _libraryMatches = Query(filter: #Predicate<LibraryEntry> { $0.key == key })
        _progress = Query(filter: #Predicate<ChapterProgress> { $0.mangaKey == key })
        _favorites = Query(filter: #Predicate<FavoriteChapter> { $0.mangaKey == key })
        _titleSettings = Query(filter: #Predicate<TitleSettings> { $0.key == key })
    }

    private var source: (any MangaSource)? { manager.source(id: manga.sourceId) }
    private var libraryEntry: LibraryEntry? { libraryMatches.first }
    private var settings: TitleSettings? { titleSettings.first }
    private var hiddenGroups: [String] { settings?.hiddenGroups ?? [] }
    private var oldestFirst: Bool { settings?.oldestFirst ?? false }
    private var isLocal: Bool { manga.sourceId == LocalSource.sourceId }

    private func change(_ edit: (TitleSettings) -> Void) { TitleSettings.edit(manga, in: context, edit) }

    private var shownTitle: String { libraryEntry?.customTitle ?? manga.title }

    private var progressByChapter: [String: ChapterProgress] {
        Dictionary(progress.map { ($0.chapterId, $0) }, uniquingKeysWith: { a, b in a.updatedAt > b.updatedAt ? a : b })
    }

    /// The chapters without the hidden groups: what is read through and counted.
    private var readable: [Chapter] { chapters.without(groups: hiddenGroups) }

    private func shown(_ map: [String: ChapterProgress], of readable: [Chapter]) -> [Chapter] {
        var list = readable
        if settings?.unreadOnly == true { list = list.filter { map[$0.id]?.completed != true } }
        if settings?.downloadedOnly == true { list = list.filter { DownloadManager.shared.isDownloaded(manga, $0) } }
        return oldestFirst ? list.reversed() : list
    }

    private func open(_ chapter: Chapter, at page: Int) {
        // A chapter of a hidden group can still be the one that was being read.
        var list = readable
        if !list.contains(where: { $0.id == chapter.id }) { list = chapters }
        session = ReaderSession(manga: manga, chapters: list, chapter: chapter, startPage: page)
    }

    var body: some View {
        let map = progressByChapter, readable = readable
        let list = shown(map, of: readable)
        return ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                header
                actions(readable)
                if let summary = manga.summary, !summary.isEmpty {
                    summaryView(summary)
                }
                if !manga.tags.isEmpty {
                    TagFlow(tags: manga.tags)
                        .padding(.horizontal)
                }
                chapterList(list, map: map)
            }
            .padding(.bottom, 40)
        }
        .background(alignment: .top) { backdrop }
        .safeAreaInset(edge: .bottom) {
            if let selection { selectionBar(selection, listed: list) }
        }
        .navigationTitle(shownTitle)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                if !isLocal, !chapters.isEmpty {
                    downloadMenu(readable, map: map)
                }
            }
            ToolbarItem(placement: .topBarTrailing) {
                if libraryEntry != nil || manga.url != nil { moreMenu }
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
        .sheet(item: $taggingFavorite) { favorite in
            EntryTagsSheet(entry: favorite)
        }
        .sheet(item: $choosingCover) { CoverPicker(favorite: $0) }
        .sheet(isPresented: $moving) {
            if let entry = libraryEntry {
                // This page is about the old source, so it closes once the title has moved.
                MoveSourceView(entry: entry, manga: manga) { dismiss() }
            }
        }
        .fullScreenCover(isPresented: $viewingCover) {
            if let url = manga.coverURL { CoverViewer(url: url, sourceId: manga.sourceId) }
        }
        .confirmationDialog("Remove from Library?", isPresented: $removing, titleVisibility: .visible) {
            Button("Remove", role: .destructive) { removeFromLibrary() }
        } message: {
            Text("Its tags and the name you gave it are forgotten. Your reading progress stays.")
        }
        .confirmationDialog("Delete \(deleting.count) download\(deleting.count == 1 ? "" : "s")?",
                            isPresented: Binding(get: { !deleting.isEmpty }, set: { if !$0 { deleting = [] } }),
                            titleVisibility: .visible, presenting: deleting) { ids in
            Button("Delete", role: .destructive) {
                ids.forEach { DownloadManager.shared.delete($0) }
                selection = nil
            }
        }
        .confirmsRemovingFavorite($unfavoriting)
    }

    private var moreMenu: some View {
        Menu("More", systemImage: "ellipsis") {
            if let entry = libraryEntry {
                Button("Tags", systemImage: "tag") { taggingEntry = entry }
                if !isLocal {
                    Toggle("Download New Chapters", systemImage: "arrow.down.circle.dotted", isOn: Binding(
                        get: { settings?.autoDownload ?? DownloadManager.autoDownloads },
                        set: { on in change { $0.autoDownload = on } }))
                    Button("Move to Another Source…", systemImage: "arrow.left.arrow.right") { moving = true }
                }
            }
            if let url = manga.url {
                ShareLink(item: url)
            }
        }
    }

    // MARK: Sections

    private var backdrop: some View {
        RemoteImage(url: manga.coverURL, sourceId: manga.sourceId, saved: libraryEntry == nil ? nil : manga)
            .frame(height: 380)
            .blur(radius: 40, opaque: true)
            .overlay(LinearGradient(colors: [.clear, Color(.systemBackground)], startPoint: .top, endPoint: .bottom))
            .opacity(0.65)
            .clipped()
            .ignoresSafeArea()
    }

    private var header: some View {
        HStack(alignment: .bottom, spacing: 16) {
            Button { viewingCover = true } label: {
                CoverCard(title: "", coverURL: manga.coverURL, sourceId: manga.sourceId, saved: libraryEntry == nil ? nil : manga)
            }
            .buttonStyle(.plain)
            .disabled(manga.coverURL == nil)
            .accessibilityLabel("View Cover")
            .frame(width: 128)
            VStack(alignment: .leading, spacing: 6) {
                Text(shownTitle)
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

    /// "Continue Ch. 42": which chapter the button opens.
    private func continueLabel(_ chapter: Chapter?) -> String {
        let verb = progress.isEmpty ? "Start" : "Continue"
        guard let chapter else { return progress.isEmpty ? "Start Reading" : "Continue" }
        if let number = chapter.number { return "\(verb) Ch. \(number.cleanNumber)" }
        return "\(verb) \(chapter.displayTitle)"
    }

    private func actions(_ readable: [Chapter]) -> some View {
        let target = readable.toContinue(from: progress)
        return GlassEffectContainer(spacing: 10) {
            VStack(spacing: 10) {
                Button {
                    if let target { open(target.chapter, at: target.page) }
                } label: {
                    Label(continueLabel(target?.chapter), systemImage: "book.fill")
                        .lineLimit(1)
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.glassProminent)
                .controlSize(.large)
                .font(.headline)
                .disabled(target == nil)

                Button {
                    if libraryEntry == nil { addToLibrary() } else { removing = true }
                } label: {
                    Label(libraryEntry == nil ? "Add to Library" : "In Library",
                          systemImage: libraryEntry == nil ? "plus" : "checkmark")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.glass)
                .font(.subheadline.weight(.semibold))
            }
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

    private func downloadMenu(_ readable: [Chapter], map: [String: ChapterProgress]) -> some View {
        let downloads = DownloadManager.shared
        // Chapters are listed newest first, so the oldest unread chapters are at the end. One group's copy of each.
        func download(next count: Int) {
            let read = Set(map.values.filter(\.completed).map(\.chapterId))
            downloads.download(Array(readable.unread(read).reversed().prefix(count)), of: manga)
        }
        return Menu {
            Button("Next Chapter", systemImage: "arrow.down.circle") {
                download(next: 1)
            }
            Button("Next 5 Chapters", systemImage: "arrow.down.circle") {
                download(next: 5)
            }
            Button("Next 10 Chapters", systemImage: "arrow.down.circle") {
                download(next: 10)
            }
            Button("All Unread", systemImage: "arrow.down.circle.fill") {
                download(next: .max)
            }
            Button("All Chapters", systemImage: "arrow.down.to.line") {
                downloads.download(Array(readable.unread([]).reversed()), of: manga)
            }
            if !downloads.downloads(for: manga.key).isEmpty {
                Divider()
                Button("Delete Downloads", systemImage: "trash", role: .destructive) {
                    deleting = downloads.downloads(for: manga.key).map(\.id)
                }
            }
        } label: {
            Image(systemName: "arrow.down.circle")
        }
    }

    private var groups: [String] { Set(chapters.map(\.group)).sorted { $0.localizedStandardCompare($1) == .orderedAscending } }

    private var filterMenu: some View {
        Menu {
            Toggle("Unread Only", systemImage: "circle", isOn: Binding(
                get: { settings?.unreadOnly ?? false }, set: { on in change { $0.unreadOnly = on } }))
            if !isLocal {
                Toggle("Downloaded Only", systemImage: "arrow.down.circle", isOn: Binding(
                    get: { settings?.downloadedOnly ?? false }, set: { on in change { $0.downloadedOnly = on } }))
            }
            if groups.count > 1 {
                Menu("Translation Groups", systemImage: "person.2") {
                    ForEach(groups, id: \.self) { group in
                        Toggle(group.isEmpty ? "No Group" : group, isOn: Binding(
                            get: { !hiddenGroups.contains(group) },
                            set: { on in setHidden(on ? hiddenGroups.filter { $0 != group } : hiddenGroups + [group]) }))
                    }
                }
            }
            if settings?.isFiltering == true {
                Button("Show All Chapters", systemImage: "xmark") {
                    change { $0.unreadOnly = false; $0.downloadedOnly = false }
                    setHidden([])
                }
            }
            Divider()
            Button("Select Chapters", systemImage: "checkmark.circle") { selection = [] }
        } label: {
            Image(systemName: settings?.isFiltering == true ? "line.3.horizontal.decrease.circle.fill" : "line.3.horizontal.decrease.circle")
                .accessibilityLabel("Filter Chapters")
        }
        .buttonStyle(.glass)
        .buttonBorderShape(.circle)
    }

    private func chapterList(_ list: [Chapter], map: [String: ChapterProgress]) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(chapters.isEmpty ? "Chapters"
                     : list.count == chapters.count ? "\(chapters.count) Chapters" : "\(list.count) of \(chapters.count) Chapters")
                    .font(.title3.bold())
                Spacer()
                if !chapters.isEmpty { filterMenu }
                Button {
                    let oldest = !oldestFirst
                    withAnimation(.snappy) { change { $0.oldestFirst = oldest } }
                } label: {
                    Image(systemName: oldestFirst ? "arrow.up" : "arrow.down")
                }
                .buttonStyle(.glass)
                .buttonBorderShape(.circle)
                .accessibilityLabel(oldestFirst ? "Oldest first" : "Newest first")
            }
            .padding(.horizontal)
            .padding(.bottom, 8)

            if let offline {
                Label("Showing saved chapters. Downloaded chapters can still be read. \(offline)", systemImage: "exclamationmark.triangle")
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
                if list.isEmpty, !chapters.isEmpty {
                    Text("No chapters match the filter.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity)
                        .padding(32)
                }
                let favorites = Dictionary(self.favorites.map { ($0.chapterId, $0) }, uniquingKeysWith: { a, _ in a })
                LazyVStack(spacing: 0) {
                    ForEach(list) { chapter in
                        chapterRow(chapter, progress: map[chapter.id], favorite: favorites[chapter.id])
                        Divider().padding(.leading)
                    }
                }
            }
        }
    }

    private func chapterRow(_ chapter: Chapter, progress: ChapterProgress?, favorite: FavoriteChapter?) -> some View {
        HStack(spacing: 0) {
            if let selection {
                Image(systemName: selection.contains(chapter.id) ? "checkmark.circle.fill" : "circle")
                    .font(.title3)
                    .foregroundStyle(.tint)
                    .padding(.leading)
            }
            chapterButton(chapter, progress: progress)
            if selection == nil {
                if let favorite {
                    Button { taggingFavorite = favorite } label: {
                        Image(systemName: "heart.fill").font(.body).foregroundStyle(.pink).padding(.horizontal, 8).padding(.vertical, 12)
                            .contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Favorite. Edit tags")
                }
                DownloadStateButton(manga: manga, chapter: chapter)
                    .font(.title3)
                    .padding(.trailing)
            }
        }
        .contextMenu {
            if selection == nil { chapterMenu(chapter, progress: progress, favorite: favorite) }
        }
    }

    private func chapterButton(_ chapter: Chapter, progress: ChapterProgress?) -> some View {
        Button {
            if selection != nil {
                selection?.formSymmetricDifference([chapter.id])
            } else {
                open(chapter, at: progress?.completed == false ? progress?.page ?? 0 : 0)
            }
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

    private func selectionBar(_ picked: Set<String>, listed: [Chapter]) -> some View {
        let targets = chapters.filter { picked.contains($0.id) }
        let all = !listed.isEmpty && listed.allSatisfy { picked.contains($0.id) }
        return HStack(spacing: 4) {
            Button(all ? "None" : "All") { selection = all ? [] : Set(listed.map(\.id)) }
            Spacer()
            Button("Read", systemImage: "checkmark.circle") {
                setRead(true, chapters: targets)
                selection = nil
            }
            .disabled(targets.isEmpty)
            Button("Unread", systemImage: "circle") {
                setRead(false, chapters: targets)
                selection = nil
            }
            .disabled(targets.isEmpty)
            if !isLocal {
                Menu("Downloads", systemImage: "arrow.down.circle") {
                    Button("Download", systemImage: "arrow.down.circle") {
                        DownloadManager.shared.download(targets.reversed(), of: manga)
                        selection = nil
                    }
                    Button("Delete Downloads", systemImage: "trash", role: .destructive) {
                        deleting = targets.filter { DownloadManager.shared.isDownloaded(manga, $0) }
                            .map { DownloadManager.id(manga: manga, chapter: $0) }
                    }
                }
                .disabled(targets.isEmpty)
            }
            Spacer()
            Button("Done") { selection = nil }.fontWeight(.semibold)
        }
        .labelStyle(.iconOnly)
        .font(.body)
        .buttonStyle(.glass)
        .padding(10)
    }

    @ViewBuilder
    private func chapterMenu(_ chapter: Chapter, progress: ChapterProgress?, favorite: FavoriteChapter?) -> some View {
        Group {
            if let favorite {
                Button("Favorite Tags…", systemImage: "tag") { taggingFavorite = favorite }
                Button("Favorite Cover…", systemImage: "crop") { choosingCover = favorite }
                Button("Remove from Favorites", systemImage: "heart.slash") { favorite.remove(asking: $unfavoriting, context: context) }
            } else {
                Button("Add to Favorites", systemImage: "heart") {
                    let favorite = FavoriteChapter(manga: manga, chapter: chapter)
                    context.insert(favorite)
                    taggingFavorite = favorite
                }
            }
            if progress?.completed == true {
                Button("Mark as Unread", systemImage: "circle") { setRead(false, chapters: [chapter]) }
            } else {
                Button("Mark as Read", systemImage: "checkmark.circle") { setRead(true, chapters: [chapter]) }
            }
            if !isLocal {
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
            Button("Mark Previous as Read", systemImage: "checkmark.circle.badge.questionmark") {
                guard let index = chapters.firstIndex(where: { $0.id == chapter.id }) else { return }
                setRead(true, chapters: Array(chapters[index...]))
            }
            Button("Select Chapters", systemImage: "checkmark.circle") { selection = [chapter.id] }
        }
    }

    // MARK: Actions

    private func load() async {
        // The list from last time shows straight away while a fresh one loads.
        let key = manga.key
        if chapters.isEmpty,
           let saved = await Task.detached(priority: .userInitiated, operation: { ChapterCache.load(for: key) }).value,
           chapters.isEmpty {
            chapters = saved.uniqued()
        }
        // History keeps titles without their description.
        if manga.summary == nil, let summary = libraryEntry?.manga.summary { manga.summary = summary }
        loading = true
        error = nil
        guard let source = await manager.loadedSource(id: manga.sourceId) else {
            // Source missing (or uninstalled): fall back to what is saved on the device.
            showOffline(reason: "The source for this title is not installed.")
            loading = false
            return
        }
        do {
            if let both = try await source.detailsAndChapters(for: manga) {
                guard !Task.isCancelled else { return }
                show(both.details)
                show(both.chapters)
                loading = false
                return
            }
        } catch {
            guard !Task.isCancelled else { return }
            showOffline(reason: error.localizedDescription)
            loading = false
            return
        }
        // Each shows as soon as it is there; the chapters don't wait for the description.
        async let details: Void = loadDetails(from: source)
        async let list: Void = loadChapters(from: source)
        _ = await (details, list)
        if !Task.isCancelled { loading = false }
    }

    private func loadDetails(from source: any MangaSource) async {
        // Without them the title still shows as the list had it; trouble with the site is reported by the chapters.
        guard let details = try? await source.mangaDetails(manga), !Task.isCancelled else { return }
        show(details)
    }

    private func loadChapters(from source: any MangaSource) async {
        do {
            let fresh = try await source.chapters(for: manga)
            guard !Task.isCancelled else { return }
            show(fresh)
        } catch {
            // Left before the answer came: that isn't the same as being offline.
            guard !Task.isCancelled else { return }
            showOffline(reason: error.localizedDescription)
        }
    }

    private func show(_ details: Manga) {
        if details != manga { manga = details }
        libraryEntry?.update(with: details)
    }

    private func show(_ list: [Chapter]) {
        let fresh = list.uniqued(), key = manga.key
        let before = chapters
        if fresh != chapters { chapters = fresh }
        offline = nil
        error = nil
        loaded = true
        Task.detached(priority: .utility) { ChapterCache.save(fresh, for: key) }
        // The library's refresh won't see these as new any more, so they are downloaded from here.
        if let entry = libraryEntry, !isLocal, settings?.autoDownload ?? DownloadManager.autoDownloads {
            let new = LibraryUpdater.gained(fresh, since: before, lastCount: entry.lastChapterCount).without(groups: hiddenGroups)
            DownloadManager.shared.download(new.reversed(), of: manga, automatic: true)
        }
        recount()
        if let entry = libraryEntry, entry.lastChapterCount != fresh.count { entry.lastChapterCount = fresh.count }
    }

    private func recount(read: Set<String>? = nil) {
        guard let entry = libraryEntry, !chapters.isEmpty else { return }
        let unread = LibraryUpdater.unread(readable, read: read ?? readIds)
        if entry.unreadCount != unread { entry.unreadCount = unread }
    }

    private func setHidden(_ groups: [String]) {
        change { $0.hiddenGroups = groups }
        guard let entry = libraryEntry else { return }
        entry.unreadCount = LibraryUpdater.unread(chapters.without(groups: groups), read: readIds)
    }

    private var readIds: Set<String> { Set(progress.filter(\.completed).map(\.chapterId)) }

    /// Shows the last known chapter list, plus anything downloaded, when the source can't be reached.
    private func showOffline(reason: String) {
        var known = ChapterCache.load(for: manga.key) ?? []
        let downloaded = DownloadManager.shared.downloads(for: manga.key).compactMap(\.chapter)
        known = (known + downloaded).uniqued()
        if known.isEmpty {
            error = reason
        } else {
            if chapters.isEmpty { chapters = known }
            offline = reason
            error = nil
        }
    }

    private func addToLibrary() {
        let entry = LibraryEntry(manga: manga)
        entry.unreadCount = LibraryUpdater.unread(readable, read: readIds)
        entry.lastChapterCount = chapters.count
        context.insert(entry)
        let hasTags = ((try? context.fetchCount(FetchDescriptor<LibraryCategory>())) ?? 0) > 0
        if hasTags { taggingEntry = entry }
    }

    private func removeFromLibrary() {
        guard let entry = libraryEntry else { return }
        CoverStore.remove(entry.key)
        context.delete(entry)
    }

    private func setRead(_ read: Bool, chapters targets: [Chapter]) {
        let map = progressByChapter
        let mangaData = ChapterProgress.encoded(manga)
        for chapter in targets {
            // A chapter without a record is unread already.
            if !read, map[chapter.id] == nil { continue }
            let record = map[chapter.id] ?? {
                let p = ChapterProgress(manga: manga, chapter: chapter, mangaData: mangaData)
                // Marked, not read: it stays out of History and Continue Reading.
                p.updatedAt = .distantPast
                context.insert(p)
                return p
            }()
            record.completed = read
            if !read { record.page = 0 }
        }
        let changed = targets.map(\.id)
        recount(read: read ? readIds.union(changed) : readIds.subtracting(changed))
    }
}
