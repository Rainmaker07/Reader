import SwiftUI

struct BrowseView: View {
    @Environment(SourceManager.self) private var manager
    @State private var uninstalling: InstalledExtension?

    var body: some View {
        List {
            Section {
                NavigationLink {
                    ExtensionsView()
                } label: {
                    Label {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Extensions").font(.body.weight(.semibold))
                            Text("Paperback & Aidoku repositories").font(.caption).foregroundStyle(.secondary)
                        }
                    } icon: {
                        Image(systemName: "puzzlepiece.extension.fill")
                    }
                }
            }

            let builtIn = manager.browsableSources.filter { $0.info.kind == .builtin }
            Section("Built-in") {
                ForEach(builtIn, id: \.info.id) { source in
                    sourceRow(source)
                }
            }

            let extensions = manager.browsableSources.filter { $0.info.kind != .builtin }
            if !extensions.isEmpty {
                Section("Installed") {
                    ForEach(extensions, id: \.info.id) { source in
                        sourceRow(source)
                    }
                }
            }
        }
        .navigationTitle("Browse")
        .navigationDestination(for: SourceInfo.self) { info in
            if let source = manager.source(id: info.id) {
                SourceView(source: source)
            }
        }
        .mangaNavigation()
        .confirmationDialog("Uninstall \(uninstalling?.info.name ?? "")?",
                            isPresented: Binding(get: { uninstalling != nil }, set: { if !$0 { uninstalling = nil } }),
                            titleVisibility: .visible) {
            Button("Uninstall", role: .destructive) {
                if let uninstalling { manager.uninstall(uninstalling) }
                uninstalling = nil
            }
        } message: {
            Text("Its settings are removed. Library titles from it stay, but can't refresh until you install it again.")
        }
    }

    private func sourceRow(_ source: any MangaSource) -> some View {
        NavigationLink(value: source.info) {
            HStack(spacing: 12) {
                SourceIcon(info: source.info)
                VStack(alignment: .leading, spacing: 3) {
                    Text(source.info.name).font(.body.weight(.medium))
                    HStack(spacing: 6) {
                        KindBadge(kind: source.info.kind)
                        if let lang = source.info.language {
                            Text(lang.uppercased()).font(.caption2).foregroundStyle(.secondary)
                        }
                        TelemetryBadge(sourceId: source.info.id)
                    }
                }
            }
        }
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            if let ext = manager.installed.first(where: { $0.info.id == source.info.id && $0.info.kind == source.info.kind }) {
                Button("Uninstall", systemImage: "trash", role: .destructive) { uninstalling = ext }
            }
        }
    }
}

/// Browse and search a single source: its home page, listings, search and filters.
struct SourceView: View {
    let source: any MangaSource

    private enum Mode: Hashable { case home, browse }

    @State private var mode: Mode = .browse
    @State private var query = ""
    @State private var items: [Manga] = []
    @State private var page = 1
    @State private var next: String?
    @State private var hasMore = true
    @State private var loading = false
    @State private var error: String?
    @State private var searchTask: Task<Void, Never>?
    @State private var listings: [SourceListing] = []
    @State private var listing: SourceListing?
    @State private var filters: [SourceFilter] = []
    @State private var selection = FilterSelection()
    @State private var showFilters = false
    @State private var generation = 0
    private let access = ContentAccess.shared

    /// Results without adult titles when the app was opened with the restricted passcode.
    private var shown: [Manga] { access.restricted ? items.filter { access.allows($0) } : items }

    private let columns = [GridItem(.adaptive(minimum: 108, maximum: 180), spacing: 14)]

    var body: some View {
        Group {
            if mode == .home && source.supportsHome && query.isEmpty {
                HomeView(source: source) { action in handle(action) }
            } else {
                grid
            }
        }
        .navigationTitle(source.info.name)
        .navigationBarTitleDisplayMode(.inline)
        .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "Search \(source.info.name)")
        .toolbar {
            if source.supportsHome {
                ToolbarItem(placement: .principal) {
                    Picker("View", selection: $mode) {
                        Text("Home").tag(Mode.home)
                        Text("Browse").tag(Mode.browse)
                    }
                    .pickerStyle(.segmented)
                    .frame(width: 180)
                }
            }
            ToolbarItemGroup(placement: .topBarTrailing) {
                if !filters.isEmpty {
                    Button("Filters", systemImage: selection.isEmpty
                           ? "line.3.horizontal.decrease.circle" : "line.3.horizontal.decrease.circle.fill") {
                        showFilters = true
                    }
                }
                Menu("More", systemImage: "ellipsis") {
                    if listings.count > 1 {
                        Picker("List", selection: Binding(get: { listing }, set: { chooseListing($0) })) {
                            ForEach(listings) { Text($0.name).tag(Optional($0)) }
                        }
                    }
                    Button("Reload", systemImage: "arrow.clockwise") { reload() }
                    NavigationLink {
                        SourceSettingsView(source: source)
                    } label: {
                        Label("Source Settings", systemImage: "gearshape")
                    }
                    if let website = SiteMemory.website(for: source.info) {
                        Button("Open Website", systemImage: "safari") { CloudflareSolver.shared.open(website) }
                    }
                }
            }
        }
        .sheet(isPresented: $showFilters) {
            FiltersView(filters: filters, selection: $selection) {
                mode = .browse
                reload()
            }
        }
        .onSubmit(of: .search) { reload() }
        .onChange(of: query) { _, newValue in
            if newValue.isEmpty { reload() }
        }
        .task {
            guard generation == 0 else { return }
            generation = 1
            listings = await source.listings()
            filters = await source.filters()
            if source.supportsHome { mode = .home }
            if listing == nil { listing = listings.first }
            if mode == .browse && items.isEmpty { reload() }
        }
        .onChange(of: mode) { _, newValue in
            if newValue == .browse && items.isEmpty && !loading { reload() }
        }
    }

    private var grid: some View {
        ScrollView {
            if let listing, query.isEmpty, listings.count > 1 {
                HStack {
                    Text(listing.name).font(.headline)
                    Spacer()
                }
                .padding(.horizontal)
            }
            LazyVGrid(columns: columns, spacing: 18) {
                ForEach(Array(shown.enumerated()), id: \.offset) { index, manga in
                    NavigationLink(value: manga) {
                        CoverCard(title: manga.title, coverURL: manga.coverURL, sourceId: source.info.id)
                    }
                    .buttonStyle(.plain)
                    .onAppear {
                        if index >= shown.count - 6 { loadMore() }
                    }
                }
            }
            .padding(.horizontal)

            if loading && items.isEmpty {
                ProgressView().padding(32)
            } else if let error {
                ContentUnavailableView {
                    Label("Couldn't Load", systemImage: "exclamationmark.triangle")
                } description: {
                    Text(error)
                } actions: {
                    Button("Try Again") { reload() }.buttonStyle(.glass)
                }
            } else if items.isEmpty {
                ContentUnavailableView.search(text: query)
            }
        }
    }

    private func chooseListing(_ new: SourceListing?) {
        listing = new
        selection = FilterSelection()
        query = ""
        reload()
    }

    private func handle(_ action: HomeAction) {
        switch action {
        case .listing(let new):
            query = ""
            listing = new
            mode = .browse
            reload()
        case .filters(let new):
            query = ""
            selection = new
            mode = .browse
            reload()
        }
    }

    private func reload() {
        searchTask?.cancel()
        items = []
        page = 1
        next = nil
        hasMore = true
        error = nil
        loadMore(force: true)
    }

    private func loadMore(force: Bool = false) {
        guard force || (!loading && hasMore) else { return }
        loading = true
        let q = query, p = page, n = next, sel = selection, list = listing
        let useListing = q.isEmpty && sel.isEmpty && list != nil && listings.count > 1
        let cacheKey = SearchCache.key(source: source.info.id, query: q, listing: useListing ? list?.id : nil, filters: sel, page: p)
        searchTask = Task {
            // The first page shows instantly from the last visit, then is replaced by a fresh copy.
            var shownFromCache = false
            if p == 1, let cached = await SearchCache.shared.get(cacheKey), !Task.isCancelled {
                items = cached.items
                shownFromCache = true
            }
            do {
                let result: SearchResults
                if useListing, let list {
                    result = try await source.listing(list, page: p)
                } else {
                    result = try await source.search(query: q, page: p, next: n, filters: sel)
                }
                guard !Task.isCancelled else { return }
                if p == 1 {
                    var seen = Set<String>()
                    items = result.items.filter { seen.insert($0.id).inserted }
                    Task { await SearchCache.shared.set(cacheKey, items: result.items, hasMore: result.hasMore, next: result.next) }
                } else {
                    let known = Set(items.map(\.id))
                    items += result.items.filter { !known.contains($0.id) }
                }
                hasMore = result.hasMore && !result.items.isEmpty
                next = result.next
                page = p + 1
            } catch {
                // Keep showing the saved results if the fresh load fails.
                if !Task.isCancelled, !shownFromCache { self.error = error.localizedDescription }
                if shownFromCache { hasMore = false }
            }
            loading = false
        }
    }
}

/// What a home-page tap asks the source screen to do (manga links navigate by themselves).
enum HomeAction {
    case listing(SourceListing)
    case filters(FilterSelection)
}
