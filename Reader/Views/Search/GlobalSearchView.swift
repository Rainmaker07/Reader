import SwiftUI

/// Searches every enabled source at once, Paperback-style.
struct GlobalSearchView: View {
    @Environment(SourceManager.self) private var manager
    @State private var query = ""
    @State private var results: [String: [Manga]] = [:]
    private let access = ContentAccess.shared
    @State private var errors: [String: String] = [:]
    @State private var pending: Set<String> = []
    @State private var task: Task<Void, Never>?
    @State private var searching = false
    /// The text the results belong to.
    @State private var searched: String?
    @FocusState private var searchFocused: Bool
    @AppStorage("search.openKeyboard") private var openKeyboard = false

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 24) {
                if query.isEmpty {
                    ContentUnavailableView("Search All Sources", systemImage: "magnifyingglass",
                                           description: Text("Results from your library and installed extensions."))
                        .padding(.top, 60)
                }
                ForEach(manager.browsableSources, id: \.info.id) { source in
                    let id = source.info.id
                    if !query.isEmpty, pending.contains(id) || !(results[id] ?? []).isEmpty || errors[id] != nil {
                        section(for: source)
                    }
                }
                if let searched, !query.isEmpty, pending.isEmpty, errors.isEmpty, results.values.allSatisfy(\.isEmpty) {
                    ContentUnavailableView.search(text: searched).padding(.top, 60)
                }
            }
            .padding(.vertical)
        }
        .navigationTitle("Search")
        .searchable(text: $query, isPresented: $searching, prompt: "Titles")
        .searchFocused($searchFocused)
        .task {
            // Only opens the keyboard when the setting asks for it.
            guard openKeyboard else { return }
            try? await Task.sleep(for: .milliseconds(250))
            searching = true
            searchFocused = true
        }
        .onSubmit(of: .search) { run() }
        .mangaNavigation()
    }

    private func section(for source: any MangaSource) -> some View {
        let id = source.info.id
        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                SourceIcon(info: source.info, size: 22)
                Text(source.info.name).font(.headline)
                if pending.contains(id) { ProgressView().controlSize(.small) }
            }
            .padding(.horizontal)

            if let error = errors[id] {
                Text(error).font(.caption).foregroundStyle(.secondary).padding(.horizontal)
            } else {
                ScrollView(.horizontal) {
                    LazyHStack(spacing: 12) {
                        ForEach((results[id] ?? []).filter { access.allows($0) }, id: \.id) { manga in
                            NavigationLink(value: manga) {
                                CoverCard(title: manga.title, coverURL: manga.coverURL, sourceId: id)
                                    .frame(width: 112)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal)
                }
                .scrollIndicators(.hidden)
            }
        }
    }

    private static func unique(_ items: [Manga]) -> [Manga] {
        var seen = Set<String>()
        return items.filter { seen.insert($0.id).inserted }
    }

    private func run() {
        guard !query.trimmingCharacters(in: .whitespaces).isEmpty else { return }
        searched = query
        task?.cancel()
        results = [:]
        errors = [:]
        let q = query
        let sources = manager.browsableSources
        pending = Set(sources.map(\.info.id))
        task = Task {
            // Saved results from the last visit appear straight away while fresh ones load.
            for source in sources {
                let key = SearchCache.key(source: source.info.id, query: q, listing: nil, filters: FilterSelection(), page: 1)
                if let cached = await SearchCache.shared.get(key), !Task.isCancelled { results[source.info.id] = Self.unique(cached.items) }
            }
            await withTaskGroup(of: (String, Result<[Manga], Error>).self) { group in
                for source in sources {
                    group.addTask {
                        do {
                            let found = try await source.search(query: q, page: 1, next: nil)
                            let key = SearchCache.key(source: source.info.id, query: q, listing: nil, filters: FilterSelection(), page: 1)
                            await SearchCache.shared.set(key, items: found.items, hasMore: found.hasMore, next: found.next)
                            return (source.info.id, .success(found.items))
                        } catch { return (source.info.id, .failure(error)) }
                    }
                }
                for await (id, result) in group {
                    guard !Task.isCancelled else { return }
                    switch result {
                    case .success(let items): results[id] = Self.unique(items)
                    case .failure(let error): if (results[id] ?? []).isEmpty { errors[id] = error.localizedDescription }
                    }
                    pending.remove(id)
                }
            }
        }
    }
}
