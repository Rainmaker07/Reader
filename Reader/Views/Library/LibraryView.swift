import SwiftData
import SwiftUI
import UniformTypeIdentifiers

struct LibraryView: View {
    @Environment(\.modelContext) private var context
    @Environment(SourceManager.self) private var sources
    @Query(sort: \LibraryEntry.addedAt, order: .reverse) private var entries: [LibraryEntry]
    @AppStorage("library.sort") private var sort: LibrarySort = .recentlyAdded
    @State private var query = ""
    @State private var importing = false
    @State private var message: String?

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

    private var visible: [LibraryEntry] {
        let filtered = query.isEmpty ? entries : entries.filter { $0.title.localizedCaseInsensitiveContains(query) }
        switch sort {
        case .recentlyAdded: return filtered
        case .recentlyRead: return filtered.sorted { ($0.lastReadAt ?? .distantPast) > ($1.lastReadAt ?? .distantPast) }
        case .title: return filtered.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
        case .unread: return filtered.sorted { $0.unreadCount > $1.unreadCount }
        }
    }

    private let columns = [GridItem(.adaptive(minimum: 108, maximum: 180), spacing: 14)]

    var body: some View {
        ScrollView {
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
                LazyVGrid(columns: columns, spacing: 18) {
                    ForEach(visible) { entry in
                        NavigationLink(value: entry.manga) {
                            CoverCard(title: entry.title, coverURL: entry.coverURLString.flatMap(URL.init(string:)),
                                      sourceId: entry.sourceId, badge: entry.unreadCount)
                        }
                        .buttonStyle(.plain)
                        .contextMenu {
                            Button("Remove from Library", systemImage: "trash", role: .destructive) {
                                context.delete(entry)
                            }
                        }
                    }
                }
                .padding(.horizontal)
                .padding(.bottom, 24)
            }
        }
        .navigationTitle("Library")
        .searchable(text: $query, prompt: "Filter library")
        .refreshable { await refreshLocal() }
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Picker("Sort", selection: $sort) {
                        ForEach(LibrarySort.allCases) { Text($0.label).tag($0) }
                    }
                } label: {
                    Image(systemName: "arrow.up.arrow.down")
                }
            }
            ToolbarItem(placement: .topBarTrailing) {
                Button("Import", systemImage: "plus") { importing = true }
            }
        }
        .fileImporter(isPresented: $importing, allowedContentTypes: Self.importTypes, allowsMultipleSelection: true) { result in
            handleImport(result)
        }
        .alert("Import", isPresented: Binding(get: { message != nil }, set: { if !$0 { message = nil } })) {
            Button("OK") { message = nil }
        } message: {
            Text(message ?? "")
        }
        .mangaNavigation()
        .task { await refreshLocal() }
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
