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

    private let columns = [GridItem(.adaptive(minimum: 108, maximum: 180), spacing: 14)]

    var body: some View {
        let shelf = shelf
        ScrollView {
            if shelf.entries.isEmpty, !access.restricted, !allEntries.isEmpty {
                ContentUnavailableView("Nothing to Show", systemImage: "eye.slash",
                                       description: Text("Your titles are hidden by a setting under Settings › Content."))
                    .padding(.top, 80)
            } else if shelf.entries.isEmpty {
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
                        Label(unreadOnly ? "Nothing Unread" : "Nothing Here", systemImage: "books.vertical")
                    } description: {
                        Text(shelf.activeCategory == nil ? "No titles match." : "No titles have this tag yet. Touch and hold a title to tag it.")
                    }
                    .padding(.top, 40)
                } else {
                    LazyVGrid(columns: columns, spacing: 18) {
                        ForEach(items) { entry in
                            let manga = entry.manga
                            NavigationLink(value: manga) {
                                CoverCard(title: entry.displayTitle, coverURL: entry.coverURLString.flatMap(URL.init(string:)),
                                          sourceId: entry.sourceId, badge: entry.unreadCount, saved: manga)
                            }
                            .buttonStyle(.plain)
                            .contextMenu { contextMenu(for: entry, categories: shelf.assignable) }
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
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Picker("Sort", selection: $sort) {
                        ForEach(LibrarySort.allCases) { Text($0.label).tag($0) }
                    }
                    Toggle("Unread Only", systemImage: "circle.fill", isOn: $unreadOnly)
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
        Button("Tags…", systemImage: "tag") { tagging = entry }
        if !categories.isEmpty {
            Menu("Tags", systemImage: "tag") {
                ForEach(categories) { category in
                    let member = entry.categoryIds.contains(category.id)
                    Button {
                        if member { entry.categoryIds.removeAll { $0 == category.id } } else { entry.categoryIds.append(category.id) }
                    } label: {
                        Label(category.name, systemImage: member ? "checkmark" : "circle")
                    }
                }
            }
        }
        if entry.unreadCount > 0 {
            Button("Mark All as Read", systemImage: "checkmark.circle") { markAll(entry, read: true) }
        } else {
            Button("Mark All as Unread", systemImage: "circle") { markAll(entry, read: false) }
        }
        Button("Remove from Library", systemImage: "trash", role: .destructive) {
            CoverStore.remove(entry.key)
            context.delete(entry)
        }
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
