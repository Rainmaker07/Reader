import SwiftData
import SwiftUI
import UniformTypeIdentifiers

struct LibraryView: View {
    @Environment(\.modelContext) private var context
    @Environment(SourceManager.self) private var sources
    @Query(sort: \LibraryEntry.addedAt, order: .reverse) private var entries: [LibraryEntry]
    @Query(sort: \LibraryCategory.order) private var categories: [LibraryCategory]
    @AppStorage("library.sort") private var sort: LibrarySort = .recentlyAdded
    @AppStorage("library.category") private var selectedCategory = ""
    @AppStorage("library.source") private var selectedSource = LocalSource.sourceId
    @AppStorage("library.unreadOnly") private var unreadOnly = false
    @AppStorage("library.autoRefresh") private var autoRefresh = true
    @State private var query = ""
    @State private var importing = false
    @State private var message: String?
    @State private var status: String?
    @State private var updating = false
    @State private var managingShelves = false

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

    private var activeCategory: LibraryCategory? { categories.first { $0.id == selectedCategory } }

    private var visible: [LibraryEntry] {
        var list = entries
        if selectedSource != Self.allSources { list = list.filter { $0.sourceId == selectedSource } }
        if let activeCategory { list = list.filter { $0.categoryIds.contains(activeCategory.id) } }
        if unreadOnly { list = list.filter { $0.unreadCount > 0 } }
        if !query.isEmpty { list = list.filter { $0.title.localizedCaseInsensitiveContains(query) } }
        switch sort {
        case .recentlyAdded: return list
        case .recentlyRead: return list.sorted { ($0.lastReadAt ?? .distantPast) > ($1.lastReadAt ?? .distantPast) }
        case .title: return list.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
        case .unread: return list.sorted { $0.unreadCount > $1.unreadCount }
        }
    }

    private static let allSources = "*"

    /// Tabs along the top: Local first, then every other installed source, then everything together.
    private var sourceTabs: [(id: String, name: String)] {
        let others = sources.sources.map(\.info).filter { $0.id != LocalSource.sourceId }
        return [(LocalSource.sourceId, "Local")] + others.map { ($0.id, $0.name) } + [(Self.allSources, "All")]
    }

    private var sourcePicker: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            GlassEffectContainer(spacing: 8) {
                HStack(spacing: 8) {
                    ForEach(sourceTabs, id: \.id) { tab in
                        chip(tab.name, selected: tab.id == selectedSource) { selectedSource = tab.id }
                    }
                }
                .padding(.horizontal)
            }
        }
        .padding(.top, 8)
    }

    private let columns = [GridItem(.adaptive(minimum: 108, maximum: 180), spacing: 14)]

    var body: some View {
        ScrollView {
            sourcePicker
            if entries.isEmpty {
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
                if !categories.isEmpty { shelfPicker }
                if let status {
                    Text(status)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .padding(.bottom, 4)
                }
                let items = visible
                if items.isEmpty {
                    ContentUnavailableView {
                        Label(unreadOnly ? "Nothing Unread" : "Nothing Here", systemImage: "books.vertical")
                    } description: {
                        Text(activeCategory == nil ? "No titles match." : "No titles on this shelf yet. Touch and hold a title to add it.")
                    }
                    .padding(.top, 40)
                } else {
                    LazyVGrid(columns: columns, spacing: 18) {
                        ForEach(items) { entry in
                            NavigationLink(value: entry.manga) {
                                CoverCard(title: entry.title, coverURL: entry.coverURLString.flatMap(URL.init(string:)),
                                          sourceId: entry.sourceId, badge: entry.unreadCount)
                            }
                            .buttonStyle(.plain)
                            .contextMenu { contextMenu(for: entry) }
                        }
                    }
                    .padding(.horizontal)
                    .padding(.bottom, 24)
                }
            }
        }
        .navigationTitle(activeCategory?.name ?? "Library")
        .searchable(text: $query, prompt: "Filter library")
        .refreshable { await refreshAll() }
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
                    Button("Edit Shelves", systemImage: "rectangle.stack") { managingShelves = true }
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
            ShelvesView()
        }
        .alert("Library", isPresented: Binding(get: { message != nil }, set: { if !$0 { message = nil } })) {
            Button("OK") { message = nil }
        } message: {
            Text(message ?? "")
        }
        .mangaNavigation()
        .task {
            await refreshLocal()
            let last = UserDefaults.standard.double(forKey: LibraryUpdater.lastRefreshKey)
            if autoRefresh, Date.now.timeIntervalSince1970 - last > 6 * 3600 { await updateLibrary() }
        }
    }

    // MARK: Pieces

    private var shelfPicker: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            GlassEffectContainer(spacing: 8) {
                HStack(spacing: 8) {
                    chip("All", selected: activeCategory == nil) { selectedCategory = "" }
                    ForEach(categories) { category in
                        chip(category.name, selected: category.id == selectedCategory) { selectedCategory = category.id }
                    }
                }
                .padding(.horizontal)
            }
        }
        .padding(.vertical, 8)
    }

    @ViewBuilder
    private func chip(_ title: String, selected: Bool, action: @escaping () -> Void) -> some View {
        if selected {
            Button(title, action: action).buttonStyle(.glassProminent)
        } else {
            Button(title, action: action).buttonStyle(.glass)
        }
    }

    @ViewBuilder
    private func contextMenu(for entry: LibraryEntry) -> some View {
        if !categories.isEmpty {
            Menu("Shelves", systemImage: "rectangle.stack") {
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
            do {
                let count = try LocalSource.importFiles(urls)
                Task { await refreshLocal(addNew: true) }
                message = "Imported \(count) item\(count == 1 ? "" : "s")."
            } catch {
                message = error.localizedDescription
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
        try? await Task.sleep(for: .seconds(4))
        status = nil
    }

    /// Keeps local series in the library in sync with the Documents folder.
    private func refreshLocal(addNew: Bool = false) async {
        guard let series = try? sources.local.allSeries() else { return }
        let known = Set(entries.map(\.key))
        for manga in series where !known.contains(manga.key) {
            if addNew || UserDefaults.standard.object(forKey: "library.autoAddLocal") as? Bool ?? true {
                context.insert(LibraryEntry(manga: manga))
            }
        }
        let present = Set(series.map(\.key))
        for entry in entries where entry.sourceId == LocalSource.sourceId && !present.contains(entry.key) {
            context.delete(entry)
        }
    }
}

/// Create, rename, reorder and delete shelves.
struct ShelvesView: View {
    @Environment(\.modelContext) private var context
    @Environment(\.dismiss) private var dismiss
    @Query(sort: \LibraryCategory.order) private var categories: [LibraryCategory]
    @State private var newName = ""
    @State private var renaming: LibraryCategory?
    @State private var renameText = ""

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(categories) { category in
                        Text(category.name)
                            .swipeActions {
                                Button("Delete", role: .destructive) { delete(category) }
                                Button("Rename") {
                                    renameText = category.name
                                    renaming = category
                                }
                                .tint(.blue)
                            }
                    }
                    .onMove(perform: move)
                } footer: {
                    Text("Shelves group titles in your library. Touch and hold a title to put it on a shelf.")
                }

                Section("New Shelf") {
                    HStack {
                        TextField("Name", text: $newName)
                            .submitLabel(.done)
                            .onSubmit(add)
                        Button("Add", action: add)
                            .disabled(newName.trimmingCharacters(in: .whitespaces).isEmpty)
                    }
                }
            }
            .navigationTitle("Shelves")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
                ToolbarItem(placement: .topBarLeading) { EditButton() }
            }
            .alert("Rename Shelf", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
                TextField("Name", text: $renameText)
                Button("Cancel", role: .cancel) { renaming = nil }
                Button("Rename") {
                    let name = renameText.trimmingCharacters(in: .whitespaces)
                    if !name.isEmpty { renaming?.name = name }
                    renaming = nil
                }
            }
        }
    }

    private func add() {
        let name = newName.trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty else { return }
        context.insert(LibraryCategory(name: name, order: (categories.map(\.order).max() ?? -1) + 1))
        newName = ""
    }

    private func delete(_ category: LibraryCategory) {
        let id = category.id
        let entries = (try? context.fetch(FetchDescriptor<LibraryEntry>())) ?? []
        for entry in entries where entry.categoryIds.contains(id) { entry.categoryIds.removeAll { $0 == id } }
        if UserDefaults.standard.string(forKey: "library.category") == id { UserDefaults.standard.set("", forKey: "library.category") }
        context.delete(category)
    }

    private func move(from source: IndexSet, to destination: Int) {
        var list = categories
        list.move(fromOffsets: source, toOffset: destination)
        for (index, category) in list.enumerated() { category.order = index }
    }
}
