import SwiftData
import SwiftUI
import UniformTypeIdentifiers

struct LibraryView: View {
    @Environment(\.modelContext) private var context
    @Environment(SourceManager.self) private var sources
    @Query(sort: \LibraryEntry.addedAt, order: .reverse) private var allEntries: [LibraryEntry]
    @Query(sort: \LibraryCategory.order) private var allCategories: [LibraryCategory]
    @Query private var favorites: [FavoriteChapter]
    private let access = ContentAccess.shared
    @AppStorage("library.sort") private var sort: LibrarySort = .recentlyAdded
    @AppStorage("library.category") private var selectedCategory = ""
    @AppStorage("library.unreadOnly") private var unreadOnly = false
    @AppStorage("library.autoRefresh") private var autoRefresh = true
    @AppStorage(ContentAccess.hideInLibraryKey) private var hideAdult = false
    @AppStorage("library.layout") private var layout: LibraryLayout = .grid
    @AppStorage("library.showContinue") private var showContinue = true
    /// Keys of the titles ticked while several are being picked; nil otherwise.
    @State private var selection: Set<String>?
    @State private var removing: [String] = []
    @State private var taggingMany = false
    @State private var session: ReaderSession?
    @Query(Self.recentReading) private var recent: [ChapterProgress]
    @State private var query = ""
    @State private var importing = false
    @State private var message: String?
    @State private var status: String?
    @State private var updating = false
    @State private var managingShelves = false
    @State private var tagging: LibraryEntry?
    @State private var renaming: LibraryEntry?
    @State private var newTitle = ""

    enum LibrarySort: String, CaseIterable, Identifiable {
        case recentlyAdded, recentlyRead, title, unread
        var id: String { rawValue }
        var label: String {
            switch self {
            case .recentlyAdded: "Recently Added"
            case .recentlyRead: "Recently Read"
            case .title: "Title"
            case .unread: "Unread"
            }
        }
    }

    enum LibraryLayout: String, CaseIterable, Identifiable {
        case grid, compact, list
        var id: String { rawValue }
        var label: String {
            switch self {
            case .grid: "Large Covers"
            case .compact: "Small Covers"
            case .list: "List"
            }
        }
    }

    /// The latest reading, for Continue Reading.
    nonisolated private static var recentReading: FetchDescriptor<ChapterProgress> {
        // Chapters only marked as read carry no time.
        let never = Date(timeIntervalSince1970: 0)
        var descriptor = FetchDescriptor<ChapterProgress>(predicate: #Predicate { $0.updatedAt > never },
                                                          sortBy: [SortDescriptor(\.updatedAt, order: .reverse)])
        descriptor.fetchLimit = 300
        return descriptor
    }

    /// What the screen shows, worked out once per redraw.
    private struct Shelf {
        /// Titles that may show right now: adult ones are hidden when the app was opened with the restricted passcode,
        /// or when the setting says so.
        var entries: [LibraryEntry]
        /// Tags, without those that only hold hidden titles.
        var categories: [LibraryCategory]
        /// Tags a title can be given: also those only favorite chapters use, which get no chip here.
        var assignable: [LibraryCategory]
        /// How many of the titles have each tag.
        var counts: [String: Int]
        var activeCategory: LibraryCategory?
    }

    private static func tagCounts(_ entries: [LibraryEntry]) -> [String: Int] {
        entries.reduce(into: [:]) { counts, entry in
            for id in entry.categoryIds { counts[id, default: 0] += 1 }
        }
    }

    private var shelf: Shelf {
        var entries = allEntries, categories = allCategories
        let hiding = access.restricted || hideAdult
        if hiding { entries = entries.filter { access.lists($0, hideAdult: hideAdult) } }
        let counts = Self.tagCounts(entries)
        if hiding {
            let all = access.restricted ? [:] : Self.tagCounts(allEntries)
            // Empty tags stay, unless this is the restricted profile.
            categories = categories.filter { counts[$0.id] != nil || (!access.restricted && all[$0.id] == nil) }
        }
        let assignable = categories
        let usedByFavorites = Set(favorites.flatMap(\.categoryIds))
        categories = categories.filter { counts[$0.id] != nil || !usedByFavorites.contains($0.id) }
        return Shelf(entries: entries, categories: categories, assignable: assignable, counts: counts,
                     activeCategory: categories.first { $0.id == selectedCategory })
    }

    private func visible(on shelf: Shelf) -> [LibraryEntry] {
        var list = shelf.entries
        if let activeCategory = shelf.activeCategory { list = list.filter { $0.categoryIds.contains(activeCategory.id) } }
        if unreadOnly { list = list.filter { $0.unreadCount > 0 } }
        if !query.isEmpty {
            let tagIds = Set(shelf.categories.filter { $0.name.localizedCaseInsensitiveContains(query) }.map(\.id))
            list = list.filter {
                $0.displayTitle.localizedCaseInsensitiveContains(query) || $0.title.localizedCaseInsensitiveContains(query)
                    || !tagIds.isDisjoint(with: $0.categoryIds)
            }
        }
        switch sort {
        case .recentlyAdded: return list
        case .recentlyRead: return list.sorted { ($0.lastReadAt ?? .distantPast) > ($1.lastReadAt ?? .distantPast) }
        case .title: return list.sorted { $0.displayTitle.localizedStandardCompare($1.displayTitle) == .orderedAscending }
        case .unread: return list.sorted { $0.unreadCount > $1.unreadCount }
        }
    }

    /// Why no title shows although the library has some.
    private func emptyReason(_ shelf: Shelf) -> String {
        if let tag = shelf.activeCategory, shelf.counts[tag.id] ?? 0 == 0 { return "No titles have this tag yet. Touch and hold a title to tag it." }
        if !query.isEmpty { return "No titles match." }
        return "Everything here has been read."
    }

    private var columns: [GridItem] {
        layout == .compact ? [GridItem(.adaptive(minimum: 80, maximum: 110), spacing: 10)]
            : [GridItem(.adaptive(minimum: 108, maximum: 180), spacing: 14)]
    }

    var body: some View {
        let shelf = shelf
        ScrollView {
            if shelf.entries.isEmpty {
                // Says the same when titles are only hidden, so the screen doesn't give that away.
                ContentUnavailableView {
                    Label("Your Library Is Empty", systemImage: "books.vertical")
                } description: {
                    Text("Import CBZ, ZIP or PDF files you own, or add titles from Browse.")
                } actions: {
                    Button("Import Files", systemImage: "square.and.arrow.down") { importing = true }
                        .buttonStyle(.glassProminent)
                }
                .padding(.top, 80)
            } else {
                if showContinue, selection == nil, query.isEmpty, shelf.activeCategory == nil {
                    continueRow(shelf.entries)
                }
                shelfPicker(shelf)
                if let status {
                    Text(status)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .padding(.bottom, 4)
                }
                let items = visible(on: shelf)
                if items.isEmpty {
                    ContentUnavailableView {
                        Label(unreadOnly && query.isEmpty ? "Nothing Unread" : "Nothing Here", systemImage: "books.vertical")
                    } description: {
                        Text(emptyReason(shelf))
                    }
                    .padding(.top, 40)
                } else if layout == .list {
                    LazyVStack(spacing: 0) {
                        ForEach(items) { entry in
                            item(entry, categories: shelf.assignable) { listRow(entry) }
                            Divider().padding(.leading, 76)
                        }
                    }
                    .padding(.bottom, 24)
                } else {
                    LazyVGrid(columns: columns, spacing: 18) {
                        ForEach(items) { entry in
                            item(entry, categories: shelf.assignable) {
                                CoverCard(title: entry.displayTitle, coverURL: entry.coverURLString.flatMap(URL.init(string:)),
                                          sourceId: entry.sourceId, badge: entry.unreadCount, saved: entry.manga)
                                    .overlay(alignment: .topLeading) {
                                        if let selection { tick(selection.contains(entry.key)).padding(8) }
                                    }
                            }
                        }
                    }
                    .padding(.horizontal)
                    .padding(.bottom, 24)
                }
            }
        }
        .navigationTitle(shelf.activeCategory?.name ?? "Library")
        .searchable(text: $query, prompt: "Filter by title or tag")
        .refreshable { await Task { await refreshAll() }.value }
        .safeAreaInset(edge: .bottom) {
            if let selection { selectionBar(selection, shown: visible(on: shelf)) }
        }
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Picker("Sort", selection: $sort) {
                        ForEach(LibrarySort.allCases) { Text($0.label).tag($0) }
                    }
                    Toggle("Unread Only", systemImage: "circle.fill", isOn: $unreadOnly)
                    Picker("Layout", selection: $layout) {
                        ForEach(LibraryLayout.allCases) { Text($0.label).tag($0) }
                    }
                    .pickerStyle(.menu)
                    Button("Select", systemImage: "checkmark.circle") { selection = [] }
                        .disabled(shelf.entries.isEmpty)
                    Divider()
                    Button("Update Library", systemImage: "arrow.clockwise") { Task { await updateLibrary() } }
                        .disabled(updating)
                    Button("Edit Tags", systemImage: "tag") { managingShelves = true }
                } label: {
                    Image(systemName: unreadOnly ? "line.3.horizontal.decrease.circle.fill" : "line.3.horizontal.decrease.circle")
                }
            }
            ToolbarItem(placement: .topBarTrailing) {
                NavigationLink {
                    DownloadsView()
                } label: {
                    Image(systemName: "arrow.down.circle")
                }
            }
            ToolbarItem(placement: .topBarTrailing) {
                Button("Import", systemImage: "plus") { importing = true }
            }
        }
        .fileImporter(isPresented: $importing, allowedContentTypes: Self.importTypes, allowsMultipleSelection: true) { result in
            handleImport(result)
        }
        .fullScreenCover(item: $session) { ReaderView(session: $0) }
        .sheet(isPresented: $taggingMany) {
            ManyTagsSheet(entries: allEntries.filter { selection?.contains($0.key) == true })
        }
        .confirmationDialog(removing.count == 1 ? "Remove from Library?" : "Remove \(removing.count) titles from your library?",
                            isPresented: Binding(get: { !removing.isEmpty }, set: { if !$0 { removing = [] } }),
                            titleVisibility: .visible, presenting: removing) { keys in
            Button("Remove", role: .destructive) { remove(keys) }
        } message: { keys in
            Text("\(keys.count == 1 ? "Its" : "Their") tags and the names you gave are forgotten. Reading progress stays in History.")
        }
        .sheet(isPresented: $managingShelves) {
            TagsManagerView()
        }
        .sheet(item: $tagging) { entry in
            EntryTagsSheet(entry: entry)
        }
        // The buttons get the title itself: closing the alert may clear `renaming` before their action runs.
        .alert("Rename", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } }), presenting: renaming) { entry in
            TextField("Title", text: $newTitle)
            Button("Save") { entry.rename(to: newTitle) }
            if entry.customTitle != nil {
                Button("Use Original Title") { entry.customTitle = nil }
            }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text("The new name is only used in your library.")
        }
        .alert("Library", isPresented: Binding(get: { message != nil }, set: { if !$0 { message = nil } })) {
            Button("OK") { message = nil }
        } message: {
            Text(message ?? "")
        }
        .mangaNavigation()
        .task {
            // Encrypted and still locked: this is only a stand-in for the real library.
            guard !Vault.shared.enabled || Vault.shared.active else { return }
            await refreshLocal()
            warmCovers()
            let last = UserDefaults.standard.double(forKey: LibraryUpdater.lastRefreshKey)
            if autoRefresh, Date.now.timeIntervalSince1970 - last > 6 * 3600 { await updateLibrary() }
        }
    }

    // MARK: Pieces

    private func shelfPicker(_ shelf: Shelf) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 10) {
                TagChip(title: "All", symbol: "books.vertical", color: .accentColor, count: shelf.entries.count,
                        selected: shelf.activeCategory == nil) { selectedCategory = "" }
                ForEach(shelf.categories) { category in
                    TagChip(title: category.name, symbol: "square.grid.2x2", color: TagColor.color(category.colorName),
                            count: shelf.counts[category.id] ?? 0,
                            selected: category.id == selectedCategory) { selectedCategory = category.id }
                }
            }
            .padding(.horizontal)
        }
        .padding(.vertical, 8)
    }

    @ViewBuilder
    private func contextMenu(for entry: LibraryEntry, categories: [LibraryCategory]) -> some View {
        Button("Rename…", systemImage: "pencil") {
            newTitle = entry.displayTitle
            renaming = entry
        }
        if categories.isEmpty {
            Button("Tags…", systemImage: "tag") { tagging = entry }
        } else {
            Menu("Tags", systemImage: "tag") {
                ForEach(categories) { category in
                    let member = entry.categoryIds.contains(category.id)
                    Button {
                        if member { entry.categoryIds.removeAll { $0 == category.id } } else { entry.categoryIds.append(category.id) }
                    } label: {
                        Label(category.name, systemImage: member ? "checkmark" : "circle")
                    }
                }
                Divider()
                Button("New Tag…", systemImage: "plus") { tagging = entry }
            }
        }
        if entry.unreadCount > 0 {
            Button("Mark All as Read", systemImage: "checkmark.circle") { markAll(entry, read: true) }
        } else {
            Button("Mark All as Unread", systemImage: "circle") { markAll(entry, read: false) }
        }
        Button("Select", systemImage: "checkmark.circle") { selection = [entry.key] }
        Button("Remove from Library", systemImage: "trash", role: .destructive) { removing = [entry.key] }
    }

    /// A title in the grid or list: a link to its page, or something to tick while selecting.
    @ViewBuilder
    private func item<Label: View>(_ entry: LibraryEntry, categories: [LibraryCategory], @ViewBuilder label: () -> Label) -> some View {
        if selection == nil {
            NavigationLink(value: entry.manga, label: label)
                .buttonStyle(.plain)
                .contextMenu { contextMenu(for: entry, categories: categories) }
        } else {
            Button { selection?.formSymmetricDifference([entry.key]) } label: { label() }
                .buttonStyle(.plain)
        }
    }

    private func tick(_ on: Bool) -> some View {
        Image(systemName: on ? "checkmark.circle.fill" : "circle")
            .font(.title2)
            .foregroundStyle(.white, on ? Color.accentColor : Color.black.opacity(0.4))
            .accessibilityLabel(on ? "Selected" : "Not selected")
    }

    private func listRow(_ entry: LibraryEntry) -> some View {
        HStack(spacing: 12) {
            if let selection { tick(selection.contains(entry.key)) }
            CoverCard(title: "", coverURL: entry.coverURLString.flatMap(URL.init(string:)), sourceId: entry.sourceId, saved: entry.manga)
                .frame(width: 48)
            VStack(alignment: .leading, spacing: 3) {
                Text(entry.displayTitle).font(.body.weight(.semibold)).lineLimit(2)
                Text(entry.unreadCount > 0 ? "\(entry.unreadCount) unread" : "Up to date")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
        }
        .padding(.horizontal)
        .padding(.vertical, 8)
        .contentShape(.rect)
    }

    // MARK: Continue Reading

    private struct Resume: Identifiable {
        let entry: LibraryEntry
        let record: ChapterProgress
        var id: String { entry.key }
    }

    /// Titles in the library with something left to read, the latest first.
    private func resumable(_ entries: [LibraryEntry]) -> [Resume] {
        let known = Dictionary(entries.map { ($0.key, $0) }, uniquingKeysWith: { a, _ in a })
        var seen = Set<String>()
        var result: [Resume] = []
        for record in recent where result.count < 10 && seen.insert(record.mangaKey).inserted {
            if let entry = known[record.mangaKey], !record.completed || entry.unreadCount > 0 {
                result.append(Resume(entry: entry, record: record))
            }
        }
        return result
    }

    @ViewBuilder
    private func continueRow(_ entries: [LibraryEntry]) -> some View {
        let items = resumable(entries)
        if !items.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                Text("Continue Reading").font(.headline).padding(.horizontal)
                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHStack(spacing: 10) {
                        ForEach(items) { item in
                            Button { resume(item.entry) } label: { continueCard(item) }
                                .buttonStyle(.plain)
                                .contextMenu {
                                    NavigationLink(value: item.entry.manga) { Label("Open Title", systemImage: "book") }
                                }
                                // Two cards fill the screen exactly.
                                .containerRelativeFrame(.horizontal, count: 2, spacing: 10)
                        }
                    }
                    .scrollTargetLayout()
                }
                .contentMargins(.horizontal, 16, for: .scrollContent)
                // A swipe comes to rest on whole cards.
                .scrollTargetBehavior(.viewAligned)
            }
            .padding(.top, 4)
        }
    }

    private func continueCard(_ item: Resume) -> some View {
        // The number alone where there is one: a chapter's name rarely fits in half a screen.
        let chapter = item.record.chapter?.number.map { "Ch. \($0.cleanNumber)" } ?? item.record.chapterTitle
        return HStack(spacing: 8) {
            CoverCard(title: "", coverURL: item.entry.coverURLString.flatMap(URL.init(string:)), sourceId: item.entry.sourceId,
                      saved: item.entry.manga)
                .frame(width: 38)
            VStack(alignment: .leading, spacing: 2) {
                Text(item.entry.displayTitle).font(.footnote.weight(.semibold)).lineLimit(2, reservesSpace: true)
                Text(item.record.completed ? "Next after \(chapter)" : chapter)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                if !item.record.completed, item.record.pageCount > 0 {
                    ProgressView(value: Double(item.record.page + 1), total: Double(item.record.pageCount))
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(7)
        .background(.fill.tertiary, in: .rect(cornerRadius: 16))
        .contentShape(.rect)
    }

    /// Opens the reader where the title was left. Without a saved chapter list, only the chapter that was read.
    private func resume(_ entry: LibraryEntry) {
        let key = entry.key, manga = entry.manga
        let records = (try? context.fetch(FetchDescriptor<ChapterProgress>(predicate: #Predicate { $0.mangaKey == key }))) ?? []
        let hidden = TitleSettings.find(key, in: context)?.hiddenGroups ?? []
        let last = records.max { $0.updatedAt < $1.updatedAt }
        Task {
            var list = await Task.detached(priority: .userInitiated) { ChapterCache.load(for: key) }.value?.uniqued() ?? []
            list = list.filter { $0.id == last?.chapterId || !hidden.contains($0.group) }
            if list.isEmpty, let chapter = last?.chapter { list = [chapter] }
            guard let target = list.toContinue(from: records) else {
                message = "Open this title once so its chapters are known."
                return
            }
            session = ReaderSession(manga: manga, chapters: list, chapter: target.chapter, startPage: target.page)
        }
    }

    // MARK: Selection

    private func selectionBar(_ picked: Set<String>, shown: [LibraryEntry]) -> some View {
        let targets = allEntries.filter { picked.contains($0.key) }
        let all = !shown.isEmpty && shown.allSatisfy { picked.contains($0.key) }
        return HStack(spacing: 6) {
            Button(all ? "None" : "All") { selection = all ? [] : Set(shown.map(\.key)) }
            Spacer()
            Button("Tags", systemImage: "tag") { taggingMany = true }
                .disabled(targets.isEmpty)
            Menu("Mark", systemImage: "checkmark.circle") {
                Button("Mark as Read", systemImage: "checkmark.circle") { markMany(targets, read: true) }
                Button("Mark as Unread", systemImage: "circle") { markMany(targets, read: false) }
                Button("Download Unread", systemImage: "arrow.down.circle") { downloadUnread(targets) }
            }
            .disabled(targets.isEmpty)
            Button("Remove", systemImage: "trash", role: .destructive) { removing = targets.map(\.key) }
                .disabled(targets.isEmpty)
            Spacer()
            Button("Done") { selection = nil }.fontWeight(.semibold)
        }
        .labelStyle(.iconOnly)
        .buttonStyle(.glass)
        .padding(10)
    }

    private func markMany(_ entries: [LibraryEntry], read: Bool) {
        let skipped = entries.filter { !LibraryUpdater.markAll($0, read: read, context: context) }.count
        if skipped > 0 { message = "\(skipped) title\(skipped == 1 ? " has" : "s have") no saved chapter list yet. Open \(skipped == 1 ? "it" : "them") once, then try again." }
        selection = nil
    }

    private func downloadUnread(_ entries: [LibraryEntry]) {
        var count = 0
        for entry in entries where entry.sourceId != LocalSource.sourceId {
            let key = entry.key
            let read = (try? context.fetch(FetchDescriptor<ChapterProgress>(predicate: #Predicate { $0.mangaKey == key && $0.completed }))) ?? []
            let ids = Set(read.map(\.chapterId))
            let hidden = TitleSettings.find(key, in: context)?.hiddenGroups ?? []
            let unread = (ChapterCache.load(for: key)?.uniqued() ?? []).without(groups: hidden).unread(ids)
            count += unread.count
            DownloadManager.shared.download(unread.reversed(), of: entry.manga)
        }
        message = count == 0 ? "There is nothing unread to download." : "\(count) chapter\(count == 1 ? "" : "s") added to the download queue."
        selection = nil
    }

    private func remove(_ keys: [String]) {
        for entry in allEntries where keys.contains(entry.key) {
            CoverStore.remove(entry.key)
            context.delete(entry)
        }
        removing = []
        selection = nil
    }

    // MARK: Actions

    private func markAll(_ entry: LibraryEntry, read: Bool) {
        if !LibraryUpdater.markAll(entry, read: read, context: context) {
            message = "Open this title once so its chapters are known, then try again."
        }
    }

    static let importTypes: [UTType] = [
        UTType(filenameExtension: "cbz") ?? .zip, .zip, .pdf, .folder,
    ]

    private func handleImport(_ result: Result<[URL], Error>) {
        switch result {
        case .success(let urls):
            Task {
                // Copying large files takes a while, so not on the main thread.
                do {
                    let count = try await Task.detached { try LocalSource.importFiles(urls) }.value
                    await refreshLocal(addNew: true)
                    message = "Imported \(count) item\(count == 1 ? "" : "s")."
                } catch {
                    message = error.localizedDescription
                }
            }
        case .failure(let error):
            message = error.localizedDescription
        }
    }

    /// Reads the covers on the device ahead of scrolling to them, away from the main thread.
    private func warmCovers() {
        let shelf = shelf
        let keys = visible(on: shelf).prefix(60).map(\.key)
        let size = CoverSettings.shared.quality.dimension
        Task.detached(priority: .utility) {
            for key in keys { _ = CoverStore.picture(for: key, maxDimension: size) }
        }
    }

    private func refreshAll() async {
        await refreshLocal()
        await updateLibrary()
    }

    /// Looks for new chapters in every title and keeps unread counts current.
    private func updateLibrary() async {
        guard !updating else { return }
        updating = true
        status = "Checking for new chapters…"
        let summary = await LibraryUpdater.refresh(context: context)
        updating = false
        if summary.newChapters > 0 {
            status = "\(summary.newChapters) new chapter\(summary.newChapters == 1 ? "" : "s") in \(summary.updated.count) title\(summary.updated.count == 1 ? "" : "s")"
        } else if summary.failed > 0 && summary.failed == summary.checked {
            status = "Couldn't check for updates. Are you online?"
        } else {
            status = "Up to date"
        }
        let shown = status
        Task {
            try? await Task.sleep(for: .seconds(4))
            if status == shown { status = nil }
        }
    }

    /// Keeps local series in the library in sync with the Documents folder.
    private func refreshLocal(addNew: Bool = false) async {
        let local = sources.local
        guard let series = try? await Task.detached(operation: { try local.allSeries() }).value else { return }
        let known = Set(allEntries.map(\.key))
        for manga in series where !known.contains(manga.key) {
            if addNew || UserDefaults.standard.object(forKey: "library.autoAddLocal") as? Bool ?? true {
                context.insert(LibraryEntry(manga: manga))
            }
        }
        let present = Dictionary(series.map { ($0.key, $0) }, uniquingKeysWith: { a, _ in a })
        for entry in allEntries where entry.sourceId == LocalSource.sourceId {
            if let manga = present[entry.key] {
                // The app's folder moves with every update of the app, and the saved cover address points into it.
                entry.update(with: entry.manga.merged(with: manga))
            } else {
                CoverStore.remove(entry.key)
                context.delete(entry)
            }
        }
    }
}
