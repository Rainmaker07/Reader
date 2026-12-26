import SwiftData
import SwiftUI

/// Finds a library title in another source and moves it there.
struct MoveSourceView: View {
    let entry: LibraryEntry
    let manga: Manga
    let done: () -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var context
    @Environment(SourceManager.self) private var manager
    @State private var sourceId = ""
    @State private var query = ""
    @State private var results: [Manga] = []
    @State private var searching = false
    @State private var error: String?
    @State private var searchTask: Task<Void, Never>?
    @State private var preparing: String?
    @State private var choice: Choice?
    private let access = ContentAccess.shared

    private struct Choice {
        let manga: Manga
        let chapters: [Chapter]
        let plan: SourceMove.Plan
    }

    private var sources: [any MangaSource] {
        manager.browsableSources.filter { $0.info.id != manga.sourceId && $0.info.id != LocalSource.sourceId }
    }

    var body: some View {
        NavigationStack {
            List {
                if sources.isEmpty {
                    Text("Install another source to move this title to it.").foregroundStyle(.secondary)
                } else {
                    Section {
                        Picker("Move To", selection: $sourceId) {
                            ForEach(sources, id: \.info.id) { Text($0.info.name).tag($0.info.id) }
                        }
                        TextField("Title", text: $query).submitLabel(.search).onSubmit(search)
                    } footer: {
                        Text("Your tags, name, reading progress and favorite chapters move along.")
                    }
                    Section {
                        if searching {
                            ProgressView().frame(maxWidth: .infinity)
                        } else if let error {
                            Text(error).foregroundStyle(.secondary)
                        } else if results.isEmpty {
                            Text("Nothing found. Try a shorter title.").foregroundStyle(.secondary)
                        }
                        ForEach(results) { result in
                            Button { prepare(result) } label: { row(result) }
                                .disabled(preparing != nil)
                        }
                    }
                }
            }
            .navigationTitle("Move to Another Source")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } } }
            .onAppear {
                guard sourceId.isEmpty else { return }
                query = manga.title
                sourceId = sources.first?.info.id ?? ""
            }
            .onChange(of: sourceId) { search() }
            .onDisappear { searchTask?.cancel() }
            .alert("Move This Title?", isPresented: Binding(get: { choice != nil }, set: { if !$0 { choice = nil } }),
                   presenting: choice) { choice in
                Button("Move") { move(choice) }
                Button("Cancel", role: .cancel) {}
            } message: { choice in
                Text(summary(choice))
            }
        }
    }

    private func row(_ result: Manga) -> some View {
        HStack(spacing: 12) {
            RemoteImage(url: result.coverURL, sourceId: result.sourceId, maxDimension: 200)
                .frame(width: 44, height: 66)
                .clipShape(.rect(cornerRadius: 8))
            VStack(alignment: .leading, spacing: 2) {
                Text(result.title).foregroundStyle(.primary).lineLimit(2)
                if let author = result.author { Text(author).font(.caption).foregroundStyle(.secondary).lineLimit(1) }
            }
            Spacer()
            if preparing == result.id { ProgressView() }
        }
    }

    private func summary(_ choice: Choice) -> String {
        var text = "“\(choice.manga.title)” has \(choice.chapters.count) chapter\(choice.chapters.count == 1 ? "" : "s")."
        let total = choice.plan.progress.count
        if total > 0 { text += " \(choice.plan.movable) of your \(total) read or started chapters are found there by their number." }
        if choice.plan.movable < total { text += " The others stay in History under the old source." }
        return text
    }

    private func search() {
        searchTask?.cancel()
        results = []
        error = nil
        let text = query.trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty, let source = manager.source(id: sourceId) else { return }
        searching = true
        searchTask = Task {
            do {
                let found = try await source.search(query: text, page: 1, next: nil)
                guard !Task.isCancelled else { return }
                results = found.items.uniqued().filter { access.allows($0) }
            } catch {
                guard !Task.isCancelled else { return }
                self.error = error.localizedDescription
            }
            searching = false
        }
    }

    private func prepare(_ result: Manga) {
        guard preparing == nil, let source = manager.source(id: result.sourceId) else { return }
        preparing = result.id
        error = nil
        Task {
            defer { preparing = nil }
            do {
                var full = result
                let chapters: [Chapter]
                if let both = try await source.detailsAndChapters(for: result) {
                    (full, chapters) = (both.details, both.chapters)
                } else {
                    full = (try? await source.mangaDetails(result)) ?? result
                    chapters = try await source.chapters(for: result)
                }
                guard !chapters.isEmpty else { throw SourceError("That title has no chapters here.") }
                choice = Choice(manga: full, chapters: chapters.uniqued(),
                                plan: SourceMove.plan(for: entry.key, to: chapters.uniqued(), context: context))
            } catch {
                self.error = error.localizedDescription
            }
        }
    }

    private func move(_ choice: Choice) {
        SourceMove.move(entry, to: choice.manga, chapters: choice.chapters, plan: choice.plan, context: context)
        dismiss()
        done()
    }
}
