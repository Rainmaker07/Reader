import SwiftData
import SwiftUI

/// Favorite chapters as a grid of covers, grouped by their title or by tag.
struct FavoritesView: View {
    @Environment(\.modelContext) private var context
    @Query(sort: \FavoriteChapter.addedAt, order: .reverse) private var allFavorites: [FavoriteChapter]
    @Query(sort: \LibraryCategory.order) private var tags: [LibraryCategory]
    @Query private var entries: [LibraryEntry]
    @AppStorage("favorites.grouping") private var grouping = FavoriteGrouping.manga
    @AppStorage("favorites.tag") private var selectedTag = ""
    @AppStorage("reader.followFavorites") private var followFavorites = true
    @AppStorage(ContentAccess.hideInLibraryKey) private var hideAdult = false
    @State private var query = ""
    @State private var session: ReaderSession?
    @State private var tagging: FavoriteChapter?
    @State private var choosingCover: FavoriteChapter?
    @State private var removing: FavoriteChapter?
    @State private var managingTags = false
    private let access = ContentAccess.shared

    private let columns = [GridItem(.adaptive(minimum: 108, maximum: 180), spacing: 14)]

    var body: some View {
        let favorites = allFavorites.filter { access.lists($0, hideAdult: hideAdult) }
        let counts = favorites.reduce(into: [String: Int]()) { counts, favorite in
            for id in favorite.categoryIds { counts[id, default: 0] += 1 }
        }
        let used = tags.filter { counts[$0.id] != nil }
        let active = used.first { $0.id == selectedTag }
        // A title renamed in the library goes by that name here too.
        let library = Dictionary(entries.map { ($0.key, $0) }, uniquingKeysWith: { a, _ in a })
        let names = library.compactMapValues(\.customTitle)
        let groups = groups(favorites, active: active, names: names)
        ScrollView {
            if favorites.isEmpty {
                // Says the same when favorites are only hidden, so the screen doesn't give that away.
                ContentUnavailableView("No Favorites Yet", systemImage: "heart",
                                       description: Text("To add a chapter, touch and hold it on a title's page, or open the \u{22EF} menu while reading."))
                    .padding(.top, 80)
            } else {
                chips(used, counts: counts, total: favorites.count, active: active)
                if groups.isEmpty {
                    ContentUnavailableView.search(text: query).padding(.top, 40)
                } else {
                    LazyVGrid(columns: columns, alignment: .leading, spacing: 16) {
                        ForEach(groups) { group in
                            Section {
                                ForEach(group.cells) { cell in
                                    card(cell, names: names, library: library, groups: groups)
                                }
                            } header: {
                                header(group)
                            }
                        }
                    }
                    .padding(.horizontal)
                    .padding(.bottom, 24)
                }
            }
        }
        .navigationTitle(active?.name ?? "Favorites")
        .searchable(text: $query, prompt: "Filter by title, chapter or tag")
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Picker("Group", selection: $grouping) {
                        ForEach(FavoriteGrouping.allCases) { Label($0.label, systemImage: $0.symbol).tag($0) }
                    }
                } label: {
                    Label(grouping.label, systemImage: grouping.symbol).labelStyle(.titleAndIcon)
                }
            }
            ToolbarItem(placement: .topBarTrailing) {
                Menu("More", systemImage: "ellipsis") {
                    Toggle("Continue with Next Favorite", systemImage: "heart.text.square", isOn: $followFavorites)
                    Button("Edit Tags", systemImage: "tag") { managingTags = true }
                }
            }
        }
        .fullScreenCover(item: $session) { ReaderView(session: $0) }
        .sheet(item: $tagging) { EntryTagsSheet(entry: $0) }
        .sheet(item: $choosingCover) { CoverPicker(favorite: $0) }
        .sheet(isPresented: $managingTags) { TagsManagerView() }
        .confirmsRemovingFavorite($removing)
        .mangaNavigation()
    }

    // MARK: Contents

    private func groups(_ favorites: [FavoriteChapter], active: LibraryCategory?, names: [String: String]) -> [FavoriteGroup] {
        var list = favorites
        if let active { list = list.filter { $0.categoryIds.contains(active.id) } }
        let text = query.trimmingCharacters(in: .whitespaces)
        if !text.isEmpty {
            let tagIds = Set(tags.filter { $0.name.localizedCaseInsensitiveContains(text) }.map(\.id))
            list = list.filter { favorite in
                favorite.mangaTitle.localizedCaseInsensitiveContains(text)
                    || favorite.chapterTitle.localizedCaseInsensitiveContains(text)
                    || names[favorite.mangaKey]?.localizedCaseInsensitiveContains(text) == true
                    || !tagIds.isDisjoint(with: favorite.categoryIds)
            }
        }
        let tagNames = Dictionary(tags.map { ($0.id, $0.name) }, uniquingKeysWith: { a, _ in a })
        // With one tag picked, its chapters aren't listed again under their other tags.
        let order = active.map { [$0.id] } ?? tags.map(\.id)
        return FavoriteGroup.make(list, by: grouping, names: names, tagOrder: order, tagNames: tagNames)
    }

    private func chips(_ used: [LibraryCategory], counts: [String: Int], total: Int, active: LibraryCategory?) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 10) {
                TagChip(title: "All", symbol: "heart", color: .accentColor, count: total, selected: active == nil) { selectedTag = "" }
                ForEach(used) { tag in
                    TagChip(title: tag.name, symbol: "square.grid.2x2", color: TagColor.color(tag.colorName),
                            count: counts[tag.id] ?? 0, selected: tag.id == active?.id) { selectedTag = tag.id }
                }
            }
            .padding(.horizontal)
            .padding(.vertical, 6)
        }
    }

    @ViewBuilder
    private func header(_ group: FavoriteGroup) -> some View {
        let count = Text("\(group.cells.count)").font(.subheadline.monospacedDigit()).foregroundStyle(.secondary)
        Group {
            switch grouping {
            case .manga:
                if let manga = group.cells.first?.favorite.manga {
                    NavigationLink(value: manga) {
                        HStack(spacing: 8) {
                            Text(group.title).font(.title3.bold()).lineLimit(1)
                            count
                            Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(.secondary)
                        }
                        .contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                } else {
                    Text(group.title).font(.title3.bold()).lineLimit(1)
                }
            case .tag:
                HStack(spacing: 8) {
                    let color = tags.first { $0.id == group.id }.map { TagColor.color($0.colorName) } ?? Color.secondary
                    Image(systemName: "square.grid.2x2").font(.subheadline.weight(.semibold)).foregroundStyle(color)
                    Text(group.title).font(.title3.bold()).lineLimit(1)
                    count
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.top, 8)
    }

    private func card(_ cell: FavoriteGroup.Cell, names: [String: String], library: [String: LibraryEntry],
                      groups: [FavoriteGroup]) -> some View {
        let favorite = cell.favorite
        return Button { open(cell, in: groups) } label: {
            CoverCard(title: favorite.chapterTitle, coverURL: favorite.coverURLString.flatMap(URL.init(string:)),
                      sourceId: favorite.sourceId, subtitle: names[favorite.mangaKey] ?? favorite.mangaTitle,
                      saved: library[favorite.mangaKey]?.manga, picture: FavoriteCovers.picture(for: favorite),
                      dots: tags.filter { favorite.categoryIds.contains($0.id) }.map { TagColor.color($0.colorName) })
        }
        .buttonStyle(.plain)
        .contextMenu {
            Button("Choose Cover…", systemImage: "crop") { choosingCover = favorite }
            Button("Tags…", systemImage: "tag") { tagging = favorite }
            if let manga = favorite.manga {
                NavigationLink(value: manga) { Label("Open Title", systemImage: "book") }
            }
            Divider()
            Button("Remove from Favorites", systemImage: "heart.slash", role: .destructive) { favorite.remove(asking: $removing, context: context) }
        }
    }

    private func open(_ cell: FavoriteGroup.Cell, in groups: [FavoriteGroup]) {
        let favorite = cell.favorite
        guard let manga = favorite.manga, let saved = favorite.chapter else { return }
        let (order, position) = FavoriteGroup.readingOrder(groups.flatMap(\.cells), from: cell.id)
        // One that can't be read back is left out, which must not shift the place of the opened one.
        var queue: [ReaderStop] = [], place = 0
        for (index, item) in order.enumerated() {
            guard let itemManga = item.manga, let itemChapter = item.chapter else { continue }
            if index == position { place = queue.count }
            queue.append(ReaderStop(manga: itemManga, chapter: itemChapter))
        }
        let mangaKey = favorite.mangaKey, progressKey = favorite.key
        let hidden = TitleSettings.find(mangaKey, in: context)?.hiddenGroups ?? []
        Task {
            let found = await ChapterPages.place(saved, mangaKey: mangaKey, hidden: hidden)
            let progress = try? context.fetch(FetchDescriptor<ChapterProgress>(predicate: #Predicate { $0.key == progressKey })).first
            session = ReaderSession(manga: manga, chapters: found.chapters, chapter: found.chapter,
                                    startPage: progress?.completed == false ? progress?.page ?? 0 : 0,
                                    queue: queue, queueIndex: place)
        }
    }
}

enum FavoriteGrouping: String, CaseIterable, Identifiable {
    case manga, tag

    var id: String { rawValue }
    var label: String { self == .manga ? "By Manga" : "By Tag" }
    var symbol: String { self == .manga ? "books.vertical" : "tag" }
}

/// One section of the favorites screen.
struct FavoriteGroup: Identifiable {
    /// A chapter in a section. One with several tags is in several sections, so the section is part of its id.
    struct Cell: Identifiable {
        let id: String
        let favorite: FavoriteChapter
    }

    /// The title's key or the tag's id.
    let id: String
    var title: String
    var cells: [Cell]

    static let untagged = "untagged"

    @MainActor
    init(id: String, title: String, items: [FavoriteChapter]) {
        self.id = id
        self.title = title
        cells = items.map { Cell(id: "\(id)|\($0.key)", favorite: $0) }
    }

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

    /// The order to read favorites in when one is opened: as on screen, before and after it. A chapter that is
    /// listed under several tags comes only once on either side.
    @MainActor
    static func readingOrder(_ cells: [Cell], from id: String) -> (favorites: [FavoriteChapter], position: Int) {
        guard let start = cells.firstIndex(where: { $0.id == id }) else { return ([], 0) }
        let opened = cells[start].favorite
        func once(_ part: ArraySlice<Cell>) -> [FavoriteChapter] {
            var seen: Set<String> = [opened.key]
            return part.map(\.favorite).filter { seen.insert($0.key).inserted }
        }
        let before = once(cells[..<start])
        return (before + [opened] + once(cells[(start + 1)...]), before.count)
    }

    @MainActor
    private static func inChapterOrder(_ items: [FavoriteChapter]) -> [FavoriteChapter] {
        items.map { (item: $0, chapter: $0.chapter) }.sorted { a, b in
            if let x = a.chapter?.volume, let y = b.chapter?.volume, x != y { return x < y }
            if let x = a.chapter?.number, let y = b.chapter?.number, x != y { return x < y }
            return a.item.chapterTitle.localizedStandardCompare(b.item.chapterTitle) == .orderedAscending
        }
        .map(\.item)
    }
}

extension FavoriteChapter {
    /// Removes it, asking first when tags or a chosen cover would be lost.
    @MainActor
    func remove(asking: Binding<FavoriteChapter?>, context: ModelContext) {
        if categoryIds.isEmpty, coverData == nil { context.delete(self) } else { asking.wrappedValue = self }
    }
}

extension View {
    func confirmsRemovingFavorite(_ favorite: Binding<FavoriteChapter?>) -> some View {
        modifier(RemoveFavoriteDialog(favorite: favorite))
    }
}

private struct RemoveFavoriteDialog: ViewModifier {
    @Binding var favorite: FavoriteChapter?
    @Environment(\.modelContext) private var context

    func body(content: Content) -> some View {
        content.confirmationDialog("Remove from Favorites?",
                                   isPresented: Binding(get: { favorite != nil }, set: { if !$0 { favorite = nil } }),
                                   titleVisibility: .visible, presenting: favorite) { favorite in
            Button("Remove", role: .destructive) { context.delete(favorite) }
        } message: { _ in
            Text("Its tags and the cover you chose are forgotten.")
        }
    }
}
