import SwiftUI

/// A search through every enabled source at once.
@MainActor
@Observable
final class GlobalSearch {
    var query = ""
    private(set) var results: [String: [Manga]] = [:]
    private(set) var errors: [String: String] = [:]
    private(set) var pending: Set<String> = []
    /// The text the results belong to.
    private(set) var searched: String?
    @ObservationIgnored private var task: Task<Void, Never>?

    func clear() {
        task?.cancel()
        results = [:]
        errors = [:]
        pending = []
        searched = nil
    }

    private static func unique(_ items: [Manga]) -> [Manga] {
        var seen = Set<String>()
        return items.filter { seen.insert($0.id).inserted }
    }

    func run(_ sources: [any MangaSource]) {
        guard !query.trimmingCharacters(in: .whitespaces).isEmpty else { return }
        searched = query
        task?.cancel()
        results = [:]
        errors = [:]
        let q = query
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

/// What a search through all sources found, one row per source. Shown in Browse while there is text in its search field.
struct GlobalSearchResults: View {
    let search: GlobalSearch
    @Environment(SourceManager.self) private var manager
    private let access = ContentAccess.shared

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 24) {
                if let searched = search.searched {
                    ForEach(manager.browsableSources, id: \.info.id) { source in
                        let id = source.info.id
                        if search.pending.contains(id) || !(search.results[id] ?? []).isEmpty || search.errors[id] != nil {
                            section(for: source)
                        }
                    }
                    if search.pending.isEmpty, search.errors.isEmpty, search.results.values.allSatisfy(\.isEmpty) {
                        ContentUnavailableView.search(text: searched).padding(.top, 60)
                    }
                } else {
                    ContentUnavailableView("Search All Sources", systemImage: "magnifyingglass",
                                           description: Text("Tap Search on the keyboard to look in your files and every installed extension."))
                        .padding(.top, 60)
                }
            }
            .padding(.vertical)
        }
    }

    private func section(for source: any MangaSource) -> some View {
        let id = source.info.id
        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                SourceIcon(info: source.info, size: 22)
                Text(source.info.name).font(.headline)
                if search.pending.contains(id) { ProgressView().controlSize(.small) }
            }
            .padding(.horizontal)

            if let error = search.errors[id] {
                Text(error).font(.caption).foregroundStyle(.secondary).padding(.horizontal)
            } else {
                ScrollView(.horizontal) {
                    LazyHStack(spacing: 12) {
                        ForEach((search.results[id] ?? []).filter { access.allows($0) }, id: \.id) { manga in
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
}
