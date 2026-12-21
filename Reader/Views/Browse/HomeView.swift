import SwiftUI

/// A source's own landing page: rows of covers, ranked lists, links and filter shortcuts.
struct HomeView: View {
    let source: any MangaSource
    var onAction: (HomeAction) -> Void

    @State private var home: SourceHome?
    @State private var error: String?
    @State private var loading = false
    @Environment(\.openURL) private var openURL
    private let access = ContentAccess.shared

    /// Links to adult titles are dropped when the app was opened with the restricted passcode.
    private func visible(_ links: [HomeLink]) -> [HomeLink] {
        guard access.restricted else { return links }
        return links.filter { link in
            if case .manga(let manga) = link.action { return access.allows(manga) }
            return true
        }
    }

    private func visible(_ mangas: [Manga]) -> [Manga] { access.restricted ? mangas.filter { access.allows($0) } : mangas }

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 26) {
                if let home {
                    ForEach(home.components) { component in
                        componentView(component)
                    }
                }
                if loading {
                    ProgressView().frame(maxWidth: .infinity).padding(32)
                } else if let error {
                    ContentUnavailableView {
                        Label("Couldn't Load", systemImage: "exclamationmark.triangle")
                    } description: {
                        Text(error)
                    } actions: {
                        Button("Try Again") { Task { await load() } }.buttonStyle(.glass)
                    }
                } else if let home, home.components.isEmpty {
                    ContentUnavailableView("Nothing Here", systemImage: "square.stack",
                                           description: Text("This source's home page is empty. Try Browse or search."))
                }
            }
            .padding(.vertical)
        }
        .refreshable { await Task { await load() }.value }
        .task { if home == nil { await load() } }
    }

    private func load() async {
        loading = home == nil
        error = nil
        do {
            home = try await source.home()
        } catch {
            guard !Task.isCancelled else { return }
            self.error = error.localizedDescription
        }
        loading = false
    }

    // MARK: Components

    @ViewBuilder
    private func componentView(_ component: HomeComponent) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            if component.title != nil || component.subtitle != nil {
                header(component)
            }
            if component.isPlaceholder {
                placeholderRow
            } else {
                switch component.kind {
                case .imageScroller(let links, _, _, _):
                    ScrollView(.horizontal, showsIndicators: false) {
                        LazyHStack(spacing: 12) {
                            ForEach(Array(visible(links).enumerated()), id: \.offset) { _, link in
                                linkView(link) {
                                    RemoteImage(url: link.imageURL, sourceId: source.info.id, maxDimension: 900)
                                        .frame(width: 280, height: 160)
                                        .clipShape(.rect(cornerRadius: 18))
                                }
                            }
                        }
                        .padding(.horizontal)
                    }

                case .bigScroller(let mangas, _):
                    ScrollView(.horizontal, showsIndicators: false) {
                        LazyHStack(spacing: 14) {
                            ForEach(visible(mangas)) { manga in
                                NavigationLink(value: manga) { BigCard(manga: manga, sourceId: source.info.id) }
                                    .buttonStyle(.plain)
                            }
                        }
                        .padding(.horizontal)
                    }

                case .scroller(let links, _):
                    ScrollView(.horizontal, showsIndicators: false) {
                        LazyHStack(alignment: .top, spacing: 12) {
                            ForEach(Array(visible(links).enumerated()), id: \.offset) { _, link in
                                linkView(link) {
                                    CoverCard(title: link.title, coverURL: link.imageURL, sourceId: source.info.id, subtitle: link.subtitle)
                                        .frame(width: 118)
                                }
                            }
                        }
                        .padding(.horizontal)
                    }

                case .mangaList(let ranking, _, let links, _):
                    LazyVStack(spacing: 0) {
                        ForEach(Array(visible(links).enumerated()), id: \.offset) { index, link in
                            linkView(link) {
                                HStack(spacing: 12) {
                                    if ranking {
                                        Text("\(index + 1)").font(.title3.weight(.bold).monospacedDigit())
                                            .foregroundStyle(.secondary).frame(width: 28)
                                    }
                                    RemoteImage(url: link.imageURL, sourceId: source.info.id, maxDimension: 200)
                                        .frame(width: 48, height: 72)
                                        .clipShape(.rect(cornerRadius: 8))
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(link.title).font(.body.weight(.medium)).lineLimit(2)
                                        if let sub = link.subtitle {
                                            Text(sub).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                                        }
                                    }
                                    Spacer(minLength: 0)
                                }
                                .padding(.vertical, 6)
                                .padding(.horizontal)
                                .contentShape(.rect)
                            }
                        }
                    }

                case .mangaChapterList(_, let entries, _):
                    LazyVStack(spacing: 0) {
                        ForEach(Array(entries.filter { access.allows($0.manga) }.enumerated()), id: \.offset) { _, entry in
                            NavigationLink(value: entry.manga) {
                                HStack(spacing: 12) {
                                    RemoteImage(url: entry.manga.coverURL, sourceId: source.info.id, maxDimension: 200)
                                        .frame(width: 48, height: 72)
                                        .clipShape(.rect(cornerRadius: 8))
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(entry.manga.title).font(.body.weight(.medium)).lineLimit(2)
                                        Text(entry.chapter.displayTitle).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                                    }
                                    Spacer(minLength: 0)
                                }
                                .padding(.vertical, 6)
                                .padding(.horizontal)
                                .contentShape(.rect)
                            }
                            .buttonStyle(.plain)
                        }
                    }

                case .filters(let items):
                    ScrollView(.horizontal, showsIndicators: false) {
                        GlassEffectContainer(spacing: 8) {
                            HStack(spacing: 8) {
                                ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                                    Button(item.title) {
                                        onAction(.filters(item.selection ?? FilterSelection()))
                                    }
                                    .buttonStyle(.glass)
                                }
                            }
                        }
                        .padding(.horizontal)
                    }

                case .links(let links):
                    LazyVStack(spacing: 0) {
                        ForEach(Array(visible(links).enumerated()), id: \.offset) { _, link in
                            linkView(link) {
                                HStack {
                                    Text(link.title)
                                    Spacer()
                                    Image(systemName: "chevron.right").font(.footnote).foregroundStyle(.tertiary)
                                }
                                .padding(.vertical, 10)
                                .padding(.horizontal)
                                .contentShape(.rect)
                            }
                        }
                    }
                }
            }
        }
    }

    private func header(_ component: HomeComponent) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            if let title = component.title { Text(title).font(.title3.weight(.bold)) }
            if let sub = component.subtitle { Text(sub).font(.subheadline).foregroundStyle(.secondary) }
        }
        .padding(.horizontal)
    }

    private var placeholderRow: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 12) {
                ForEach(0..<5, id: \.self) { _ in
                    RoundedRectangle(cornerRadius: 12).fill(.quaternary).frame(width: 118, height: 177)
                }
            }
            .padding(.horizontal)
        }
        .redacted(reason: .placeholder)
    }

    /// Wraps a link's content in whatever its tap should do.
    @ViewBuilder
    private func linkView<Content: View>(_ link: HomeLink, @ViewBuilder content: () -> Content) -> some View {
        switch link.action {
        case .manga(let manga):
            NavigationLink(value: manga, label: content).buttonStyle(.plain)
        case .listing(let listing):
            Button { onAction(.listing(listing)) } label: { content() }.buttonStyle(.plain)
        case .url(let url):
            Button { openURL(url) } label: { content() }.buttonStyle(.plain)
        case nil:
            content()
        }
    }
}

private struct BigCard: View {
    let manga: Manga
    let sourceId: String

    var body: some View {
        RemoteImage(url: manga.coverURL, sourceId: sourceId, maxDimension: 900)
            .frame(width: 300, height: 190)
            .overlay(alignment: .bottomLeading) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(manga.title).font(.headline).lineLimit(2)
                    if let author = manga.author { Text(author).font(.caption).foregroundStyle(.secondary) }
                }
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(.ultraThinMaterial)
            }
            .clipShape(.rect(cornerRadius: 22))
    }
}
