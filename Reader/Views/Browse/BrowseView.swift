import SwiftUI

struct BrowseView: View {
    @Environment(SourceManager.self) private var manager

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
                    }
                }
            }
        }
    }
}

/// Browse and search a single source.
struct SourceView: View {
    let source: any MangaSource
    @State private var query = ""
    @State private var items: [Manga] = []
    @State private var page = 1
    @State private var next: String?
    @State private var hasMore = true
    @State private var loading = false
    @State private var error: String?
    @State private var searchTask: Task<Void, Never>?

    private let columns = [GridItem(.adaptive(minimum: 108, maximum: 180), spacing: 14)]

    var body: some View {
        ScrollView {
            LazyVGrid(columns: columns, spacing: 18) {
                ForEach(Array(items.enumerated()), id: \.offset) { index, manga in
                    NavigationLink(value: manga) {
                        CoverCard(title: manga.title, coverURL: manga.coverURL, sourceId: source.info.id)
                    }
                    .buttonStyle(.plain)
                    .onAppear {
                        if index >= items.count - 6 { loadMore() }
                    }
                }
            }
            .padding(.horizontal)

            if loading {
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
        .navigationTitle(source.info.name)
        .navigationBarTitleDisplayMode(.inline)
        .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "Search \(source.info.name)")
        .toolbar {
            if let website = source.info.website {
                ToolbarItem(placement: .topBarTrailing) {
                    Menu("More", systemImage: "ellipsis") {
                        Button("Open Website", systemImage: "safari") {
                            CloudflareSolver.shared.open(website)
                        }
                        Button("Reload", systemImage: "arrow.clockwise") { reload() }
                    }
                }
            }
        }
        .onSubmit(of: .search) { reload() }
        .onChange(of: query) { _, newValue in
            if newValue.isEmpty { reload() }
        }
        .task { if items.isEmpty { reload() } }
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
        let q = query, p = page, n = next
        searchTask = Task {
            do {
                let result = try await source.search(query: q, page: p, next: n)
                guard !Task.isCancelled else { return }
                let known = Set(items.map(\.id))
                items += result.items.filter { !known.contains($0.id) }
                hasMore = result.hasMore && !result.items.isEmpty
                next = result.next
                page = p + 1
            } catch {
                if !Task.isCancelled { self.error = error.localizedDescription }
            }
            loading = false
        }
    }
}
