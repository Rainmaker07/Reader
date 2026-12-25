import SwiftData
import SwiftUI

/// Favorite chapters, grouped by their title or by tag.
struct FavoritesView: View {
    @Environment(\.modelContext) private var context
    @Query(sort: \FavoriteChapter.addedAt, order: .reverse) private var allFavorites: [FavoriteChapter]
    @Query(sort: \LibraryCategory.order) private var tags: [LibraryCategory]
    @Query private var entries: [LibraryEntry]
    @AppStorage("favorites.grouping") private var grouping = FavoriteGrouping.manga
    @AppStorage(ContentAccess.hideInLibraryKey) private var hideAdult = false
    @State private var query = ""
    @State private var session: ReaderSession?
    @State private var tagging: FavoriteChapter?
    @State private var managingTags = false
    private let access = ContentAccess.shared

    var body: some View {
        let favorites = allFavorites.filter { access.lists($0, hideAdult: hideAdult) }
        // A title renamed in the library goes by that name here too.
        let names = Dictionary(entries.compactMap { e in e.customTitle.map { (e.key, $0) } }, uniquingKeysWith: { a, _ in a })
        let tagsById = Dictionary(tags.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let found = matching(favorites, names: names, tags: tagsById)
        List {
            if !favorites.isEmpty {
                Picker("Group By", selection: $grouping) {
                    ForEach(FavoriteGrouping.allCases) { Text($0.label).tag($0) }
                }
                .pickerStyle(.segmented)
                .listRowBackground(Color.clear)
                .listRowInsets(EdgeInsets())
            }
            ForEach(FavoriteGroup.make(found, by: grouping, names: names, tagOrder: tags.map(\.id),
                                       tagNames: tagsById.mapValues(\.name))) { group in
                Section {
                    ForEach(group.items) { favorite in
                        row(favorite, names: names, tags: tagsById)
                    }
                } header: {
                    header(group, tags: tagsById)
                }
            }
        }
        .overlay {
            if favorites.isEmpty {
                ContentUnavailableView("No Favorites", systemImage: "heart", description: Text(emptyText))
            } else if found.isEmpty {
                ContentUnavailableView.search(text: query)
            }
        }
        .navigationTitle("Favorites")
        .searchable(text: $query, prompt: "Titles, chapters or tags")
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button("Manage Tags", systemImage: "tag") { managingTags = true }
            }
        }
        .fullScreenCover(item: $session) { ReaderView(session: $0) }
        .sheet(item: $tagging) { EntryTagsSheet(entry: $0) }
        .sheet(isPresented: $managingTags) { TagsManagerView() }
        .mangaNavigation()
    }

    private var emptyText: String {
        if !access.restricted, !allFavorites.isEmpty { return "Your favorites are hidden by a setting under Settings › Content." }
        return "Touch and hold a chapter, or use the menu in the reader, to add it here."
    }

    private func matching(_ favorites: [FavoriteChapter], names: [String: String], tags: [String: LibraryCategory]) -> [FavoriteChapter] {
        let text = query.trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty else { return favorites }
        return favorites.filter { favorite in
            favorite.mangaTitle.localizedCaseInsensitiveContains(text)
                || favorite.chapterTitle.localizedCaseInsensitiveContains(text)
                || names[favorite.mangaKey]?.localizedCaseInsensitiveContains(text) == true
                || favorite.categoryIds.contains { tags[$0]?.name.localizedCaseInsensitiveContains(text) == true }
        }
    }

    @ViewBuilder
    private func header(_ group: FavoriteGroup, tags: [String: LibraryCategory]) -> some View {
        switch grouping {
        case .manga:
            if let manga = group.items.first?.manga {
                NavigationLink(value: manga) {
                    HStack(spacing: 10) {
                        CoverCard(title: "", coverURL: manga.coverURL, sourceId: manga.sourceId).frame(width: 34)
                        Text(group.title).font(.headline).foregroundStyle(Color.primary).lineLimit(2)
                        Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                    }
                }
                .buttonStyle(.plain)
                .textCase(nil)
            } else {
                Text(group.title).textCase(nil)
            }
        case .tag:
            Label {
                Text(group.title).font(.headline).foregroundStyle(Color.primary)
            } icon: {
                Image(systemName: "tag.fill").foregroundStyle(tags[group.id].map { TagColor.color($0.colorName) } ?? Color.secondary)
            }
            .textCase(nil)
        }
    }

    private func row(_ favorite: FavoriteChapter, names: [String: String], tags: [String: LibraryCategory]) -> some View {
        Button { open(favorite) } label: {
            HStack(spacing: 12) {
                if grouping == .tag {
                    CoverCard(title: "", coverURL: favorite.coverURLString.flatMap(URL.init(string:)), sourceId: favorite.sourceId)
                        .frame(width: 44)
                }
                VStack(alignment: .leading, spacing: 3) {
                    if grouping == .tag {
                        Text(names[favorite.mangaKey] ?? favorite.mangaTitle).font(.body.weight(.semibold)).lineLimit(1)
                        Text(favorite.chapterTitle).font(.subheadline).foregroundStyle(.secondary).lineLimit(2)
                    } else {
                        Text(favorite.chapterTitle).font(.body.weight(.medium)).lineLimit(2)
                    }
                    let own = self.tags.filter { favorite.categoryIds.contains($0.id) }
                    if !own.isEmpty {
                        HStack(spacing: 10) {
                            ForEach(own) { tag in
                                HStack(spacing: 4) {
                                    Circle().fill(TagColor.color(tag.colorName)).frame(width: 7, height: 7)
                                    Text(tag.name).lineLimit(1)
                                }
                            }
                        }
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    }
                }
                Spacer(minLength: 0)
            }
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .swipeActions {
            Button("Remove", systemImage: "heart.slash", role: .destructive) { context.delete(favorite) }
            Button("Tags", systemImage: "tag") { tagging = favorite }.tint(.indigo)
        }
        .contextMenu {
            Button("Tags…", systemImage: "tag") { tagging = favorite }
            if let manga = favorite.manga {
                NavigationLink(value: manga) { Label("Open Title", systemImage: "book") }
            }
            Button("Remove from Favorites", systemImage: "heart.slash", role: .destructive) { context.delete(favorite) }
        }
    }

    private func open(_ favorite: FavoriteChapter) {
        guard let manga = favorite.manga, let saved = favorite.chapter else { return }
        let mangaKey = favorite.mangaKey, progressKey = favorite.key
        Task {
            // The title's saved chapter list lets the reader go on to the next chapter.
            let list = await Task.detached(priority: .userInitiated) { ChapterCache.load(for: mangaKey) }.value ?? []
            let current = list.first { $0.id == saved.id }
            let progress = try? context.fetch(FetchDescriptor<ChapterProgress>(predicate: #Predicate { $0.key == progressKey })).first
            session = ReaderSession(manga: manga, chapters: current == nil ? [saved] : list, chapter: current ?? saved,
                                    startPage: progress?.completed == false ? progress?.page ?? 0 : 0)
        }
    }
}

enum FavoriteGrouping: String, CaseIterable, Identifiable {
    case manga, tag

    var id: String { rawValue }
    var label: String { self == .manga ? "By Manga" : "By Tag" }
}

/// One section of the favorites screen.
struct FavoriteGroup: Identifiable {
    /// The title's key or the tag's id.
    let id: String
    var title: String
    var items: [FavoriteChapter]

    static let untagged = "untagged"

    /// `names` are titles renamed in the library. A chapter with several tags is listed under each of them.
    @MainActor
    static func make(_ favorites: [FavoriteChapter], by grouping: FavoriteGrouping, names: [String: String],
                     tagOrder: [String], tagNames: [String: String] = [:]) -> [FavoriteGroup] {
        switch grouping {
        case .manga:
            return Dictionary(grouping: favorites, by: \.mangaKey).map { key, items in
                FavoriteGroup(id: key, title: names[key] ?? items[0].mangaTitle, items: inChapterOrder(items))
            }
            .sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
        case .tag:
            var groups = tagOrder.compactMap { id -> FavoriteGroup? in
                let items = favorites.filter { $0.categoryIds.contains(id) }
                return items.isEmpty ? nil : FavoriteGroup(id: id, title: tagNames[id] ?? "", items: items)
            }
            let known = Set(tagOrder)
            let rest = favorites.filter { known.isDisjoint(with: $0.categoryIds) }
            if !rest.isEmpty { groups.append(FavoriteGroup(id: untagged, title: "No Tag", items: rest)) }
            return groups
        }
    }

    private static func inChapterOrder(_ items: [FavoriteChapter]) -> [FavoriteChapter] {
        items.map { (item: $0, chapter: $0.chapter) }.sorted { a, b in
            if let x = a.chapter?.volume, let y = b.chapter?.volume, x != y { return x < y }
            if let x = a.chapter?.number, let y = b.chapter?.number, x != y { return x < y }
            return a.item.chapterTitle.localizedStandardCompare(b.item.chapterTitle) == .orderedAscending
        }
        .map(\.item)
    }
}
