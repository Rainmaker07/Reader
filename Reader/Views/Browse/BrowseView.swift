import SwiftUI

private enum BrowsePage: Hashable { case extensions }

/// The installed sources, and a search through all of them at once.
struct BrowseView: View {
    let visits: Int
    @Environment(SourceManager.self) private var manager
    @State private var uninstalling: InstalledExtension?
    @State private var search = GlobalSearch()
    @State private var searching = false
    @State private var handledVisits = 0
    @FocusState private var searchFocused: Bool
    @AppStorage("search.openKeyboard") private var openKeyboard = false

    var body: some View {
        Group {
            if search.query.isEmpty { sourceList } else { GlobalSearchResults(search: search) }
        }
        .navigationTitle("Browse")
        .searchable(text: $search.query, isPresented: $searching,
                    placement: .navigationBarDrawer(displayMode: .always), prompt: "Search all sources")
        .searchFocused($searchFocused)
        .onSubmit(of: .search) { search.run(manager.browsableSources) }
        .onChange(of: search.query) { _, text in if text.isEmpty { search.clear() } }
        .onChange(of: visits, initial: true) {
            // Only opens the keyboard when the setting asks for it, and not when coming back from a source.
            guard visits != handledVisits else { return }
            handledVisits = visits
            guard openKeyboard else { return }
            Task {
                try? await Task.sleep(for: .milliseconds(250))
                searching = true
                searchFocused = true
            }
        }
        .navigationDestination(for: SourceInfo.self) { info in
            if let source = manager.source(id: info.id) {
                SourceView(source: source)
            }
        }
        .navigationDestination(for: BrowsePage.self) { _ in ExtensionsView() }
        .mangaNavigation()
    }

    private var sourceList: some View {
        List {
            Section {
                NavigationLink(value: BrowsePage.extensions) {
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
        .modifier(UninstallDialog(uninstalling: $uninstalling))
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

/// Asks before an extension goes, as its settings and logins go with it.
struct UninstallDialog: ViewModifier {
    @Binding var uninstalling: InstalledExtension?
    @Environment(SourceManager.self) private var manager

    func body(content: Content) -> some View {
        content.confirmationDialog(
            "Uninstall \(uninstalling?.info.name ?? "")?",
            isPresented: Binding(get: { uninstalling != nil }, set: { if !$0 { uninstalling = nil } }),
            titleVisibility: .visible, presenting: uninstalling) { ext in
            Button("Uninstall", role: .destructive) { manager.uninstall(ext) }
        } message: { _ in
            Text("Its settings are removed. Library titles from it stay, but can't refresh until you install it again.")
        }
    }
}

/// Browse and search a single source: its home page, listings, search and filters.
struct SourceView: View {
    let source: any MangaSource

    private enum Mode: Hashable { case home, browse }

    private struct Request {
        var query: String
        var filters: FilterSelection
        /// Set when a list is shown instead of a search.
        var listing: SourceListing?
    }

    @State private var mode: Mode = .browse
    @State private var query = ""
    @State private var items: [Manga] = []
    @State private var page = 1
    @State private var next: String?
    @State private var hasMore = true
    /// Pages in a row that brought nothing new.
    @State private var emptyPages = 0
    @State private var loading = false
    @State private var error: String?
    @State private var searchTask: Task<Void, Never>?
    @State private var listings: [SourceListing] = []
    @State private var listing: SourceListing?
    /// The list was chosen, on the home page or in the menu, so it is shown even if it is the source's only one.
    @State private var picked = false
    @State private var filters: [SourceFilter] = []
    @State private var selection = FilterSelection()
    @State private var showFilters = false
    @State private var started = false
    /// Changed to load the home page anew.
    @State private var homeVisit = 0
    /// What the grid shows. Later pages ask for the same thing, whatever has been typed or picked since.
    @State private var request: Request?
    private let access = ContentAccess.shared

    /// Results without adult titles when the app was opened with the restricted passcode.
    private var shown: [Manga] { access.restricted ? items.filter { access.allows($0) } : items }

    private var showsHome: Bool { mode == .home && source.supportsHome && query.isEmpty }

    private let columns = [GridItem(.adaptive(minimum: 108, maximum: 180), spacing: 14)]

    var body: some View {
        Group {
            if showsHome {
                HomeView(source: source) { action in handle(action) }.id(homeVisit)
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
                    Button("Reload", systemImage: "arrow.clockwise") {
                        if showsHome { homeVisit += 1 } else { reload() }
                    }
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
            // Back to the list, unless nothing was searched for.
            if newValue.isEmpty, request?.query.isEmpty == false { mode == .home ? reset() : reload() }
        }
        .task {
            guard !started else { return }
            started = true
            if source.supportsHome { mode = .home }
            async let loadedListings = source.listings()
            async let loadedFilters = source.filters()
            listings = await loadedListings
            // Titles don't wait for the filters, which some sources have to fetch.
            if !Task.isCancelled {
                if listing == nil { listing = listings.first }
                if mode == .browse && items.isEmpty && request == nil { reload() }
            }
            filters = await loadedFilters
            // Left before the lists came: ask again next time.
            if Task.isCancelled { started = false }
        }
        .onChange(of: mode) { _, newValue in
            if newValue == .browse && items.isEmpty && !loading { reload() }
        }
    }

    private var grid: some View {
        ScrollView {
            if let listing = request?.listing, query.isEmpty {
                HStack {
                    Text(listing.name).font(.headline)
                    Spacer()
                }
                .padding(.horizontal)
            }
            let list = shown
            LazyVGrid(columns: columns, spacing: 18) {
                ForEach(Array(list.enumerated()), id: \.element.id) { index, manga in
                    NavigationLink(value: manga) {
                        CoverCard(title: manga.title, coverURL: manga.coverURL, sourceId: source.info.id)
                    }
                    .buttonStyle(.plain)
                    .onAppear {
                        if index >= list.count - 6 { loadMore() }
                    }
                }
            }
            .padding(.horizontal)

            if items.isEmpty && (loading || (request == nil && query.isEmpty)) {
                ProgressView().padding(32)
            } else if let error {
                ContentUnavailableView {
                    Label("Couldn't Load", systemImage: "exclamationmark.triangle")
                } description: {
                    Text(error)
                } actions: {
                    // A later page that failed is asked for again without losing the ones before it.
                    Button("Try Again") { items.isEmpty ? reload() : loadMore(force: true) }.buttonStyle(.glass)
                }
            } else if loading {
                ProgressView().padding(20)
            } else if list.isEmpty {
                if let request {
                    ContentUnavailableView.search(text: request.query)
                } else {
                    // Something is being typed that hasn't been searched for yet.
                    ContentUnavailableView("Search \(source.info.name)", systemImage: "magnifyingglass",
                                           description: Text("Tap Search on the keyboard."))
                }
            }
        }
    }

    private func chooseListing(_ new: SourceListing?) {
        listing = new
        picked = true
        selection = FilterSelection()
        query = ""
        mode = .browse
        reload()
    }

    private func handle(_ action: HomeAction) {
        switch action {
        case .listing(let new):
            query = ""
            // Filters from before would turn this into a search.
            selection = FilterSelection()
            listing = new
            picked = true
            mode = .browse
            reload()
        case .filters(let new):
            query = ""
            selection = new
            mode = .browse
            reload()
        }
    }

    private func reset() {
        searchTask?.cancel()
        request = nil
        items = []
        page = 1
        next = nil
        hasMore = true
        emptyPages = 0
        error = nil
        loading = false
    }

    private func reload() {
        reset()
        let useListing = query.isEmpty && selection.isEmpty && (picked || listings.count > 1)
        request = Request(query: query, filters: selection, listing: useListing ? listing : nil)
        loadMore(force: true)
    }

    private func loadMore(force: Bool = false) {
        guard let request, force || (!loading && hasMore && error == nil) else { return }
        loading = true
        error = nil
        let p = page, n = next
        let cacheKey = SearchCache.key(source: source.info.id, query: request.query, listing: request.listing?.id,
                                       filters: request.filters, page: p)
        // A reload cancels this task and starts its own, so once cancelled it must not touch the screen's state.
        searchTask = Task {
            // The first page shows instantly from the last visit, then is replaced by a fresh copy.
            var shownFromCache = false
            if p == 1, let cached = await SearchCache.shared.get(cacheKey), !Task.isCancelled {
                items = cached.items.uniqued()
                shownFromCache = true
            }
            do {
                let result: SearchResults
                if let list = request.listing {
                    result = try await source.listing(list, page: p)
                } else {
                    result = try await source.search(query: request.query, page: p, next: n, filters: request.filters)
                }
                guard !Task.isCancelled else { return }
                let before = p == 1 ? 0 : items.count
                if p == 1 {
                    let fresh = result.items.uniqued()
                    if fresh != items { items = fresh }
                    Task { await SearchCache.shared.set(cacheKey, items: result.items, hasMore: result.hasMore, next: result.next) }
                } else {
                    items += result.items.uniqued(after: items)
                }
                hasMore = result.hasMore && !result.items.isEmpty
                next = result.next
                page = p + 1
                loading = false
                emptyPages = items.count > before ? 0 : emptyPages + 1
                // Scrolling is what asks for more. A page of titles already listed doesn't grow the list, and with
                // titles hidden there may be too few to scroll.
                let stuck = emptyPages > 0 && emptyPages <= 3
                if hasMore, stuck || (access.restricted && page <= 6 && shown.count < 12) { loadMore() }
            } catch {
                guard !Task.isCancelled else { return }
                // Keep showing the saved results if the fresh load fails.
                if shownFromCache { hasMore = false } else { self.error = error.localizedDescription }
                loading = false
            }
        }
    }
}

/// What a home-page tap asks the source screen to do (manga links navigate by themselves).
enum HomeAction {
    case listing(SourceListing)
    case filters(FilterSelection)
}
