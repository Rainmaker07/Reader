import SwiftData
import SwiftUI

struct ReaderView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var context
    @Environment(SourceManager.self) private var manager
    @AppStorage("reader.mode") private var defaultMode: ReadingMode = .rightToLeft
    @AppStorage("reader.keepAwake") private var keepAwake = true

    let session: ReaderSession

    @State private var chapter: Chapter
    @State private var pages: [Page] = []
    @State private var current: Int? = 0
    @State private var loading = true
    @State private var error: String?
    @State private var overlay = true
    @State private var mode: ReadingMode?
    @State private var headers: [String: String] = [:]
    @State private var pendingStart: Int
    @State private var preload = NextChapterPreload()

    init(session: ReaderSession) {
        self.session = session
        _chapter = State(initialValue: session.chapter)
        _pendingStart = State(initialValue: session.startPage)
    }

    private var activeMode: ReadingMode { mode ?? session.manga.viewer ?? defaultMode }
    private var chapterIndex: Int? { session.chapters.firstIndex(of: chapter) }
    /// Chapters are listed newest first, so the "next" chapter has a lower index.
    private var nextChapter: Chapter? { chapterIndex.flatMap { $0 > 0 ? session.chapters[$0 - 1] : nil } }
    private var previousChapter: Chapter? { chapterIndex.flatMap { $0 + 1 < session.chapters.count ? session.chapters[$0 + 1] : nil } }
    private var source: (any MangaSource)? { manager.source(id: session.manga.sourceId) }

    var body: some View {
        GeometryReader { geo in
            ZStack {
                Color.black.ignoresSafeArea()
                content(size: geo.size)
                    .ignoresSafeArea()
                    .onTapGesture(coordinateSpace: .local) { location in
                        handleTap(at: location, width: geo.size.width)
                    }
            }
        }
        .overlay(alignment: .top) { if overlay { topBar.transition(.move(edge: .top).combined(with: .opacity)) } }
        .overlay(alignment: .bottom) { if overlay { bottomBar.transition(.move(edge: .bottom).combined(with: .opacity)) } }
        .animation(.smooth(duration: 0.25), value: overlay)
        .statusBarHidden(!overlay)
        .persistentSystemOverlays(overlay ? .automatic : .hidden)
        .preferredColorScheme(.dark)
        .task(id: chapter.id) { await loadChapter() }
        .onChange(of: current) { _, newValue in
            let index = newValue ?? 0
            saveProgress(index)
            prefetch(from: index + 1)
            if !pages.isEmpty, index >= pages.count - 4 { preloadNextChapter() }
        }
        .onAppear { UIApplication.shared.isIdleTimerDisabled = keepAwake }
        .onDisappear {
            UIApplication.shared.isIdleTimerDisabled = false
            Task { await ImageLoader.shared.cancelPrefetch() }
        }
    }

    // MARK: Content

    @ViewBuilder
    private func content(size: CGSize) -> some View {
        if loading {
            ProgressView().tint(.white).controlSize(.large)
        } else if let error {
            ContentUnavailableView {
                Label("Couldn't Load Chapter", systemImage: "exclamationmark.triangle")
            } description: {
                Text(error)
            } actions: {
                Button("Try Again") { Task { await loadChapter() } }.buttonStyle(.glass)
            }
            .foregroundStyle(.white)
        } else if pages.isEmpty {
            ContentUnavailableView("No Pages", systemImage: "doc", description: Text("This chapter has no pages."))
        } else if activeMode == .webtoon {
            webtoon(size: size)
        } else {
            paged(size: size)
        }
    }

    private func paged(size: CGSize) -> some View {
        let vertical = activeMode == .vertical
        return ScrollView(vertical ? .vertical : .horizontal) {
            Group {
                if vertical {
                    LazyVStack(spacing: 0) { pageViews(size: size, zoomable: true) }
                } else {
                    LazyHStack(spacing: 0) { pageViews(size: size, zoomable: true) }
                }
            }
            .scrollTargetLayout()
        }
        .scrollTargetBehavior(.paging)
        .scrollPosition(id: $current)
        .scrollIndicators(.hidden)
        .environment(\.layoutDirection, activeMode == .rightToLeft ? .rightToLeft : .leftToRight)
    }

    @ViewBuilder
    private func pageViews(size: CGSize, zoomable: Bool) -> some View {
        ForEach(pages.indices, id: \.self) { index in
            PageView(page: pages[index], index: index, headers: headers, zoomable: zoomable, fit: true)
                .frame(width: size.width, height: size.height)
                .environment(\.layoutDirection, .leftToRight)
                .id(index)
        }
        chapterEndCard
            .frame(width: size.width, height: size.height)
            .environment(\.layoutDirection, .leftToRight)
            .id(pages.count)
    }

    private func webtoon(size: CGSize) -> some View {
        ScrollView(.vertical) {
            LazyVStack(spacing: 0) {
                ForEach(pages.indices, id: \.self) { index in
                    PageView(page: pages[index], index: index, headers: headers, zoomable: false, fit: false)
                        .frame(width: size.width)
                        .id(index)
                }
                chapterEndCard
                    .frame(width: size.width, height: size.height * 0.6)
                    .id(pages.count)
            }
            .scrollTargetLayout()
        }
        .scrollPosition(id: $current, anchor: .top)
        .scrollIndicators(.hidden)
    }

    private var chapterEndCard: some View {
        VStack(spacing: 16) {
            Text("End of \(chapter.displayTitle)")
                .font(.headline)
                .foregroundStyle(.white)
            if let next = nextChapter {
                Button {
                    open(next)
                } label: {
                    Label("Next: \(next.displayTitle)", systemImage: "chevron.forward")
                        .lineLimit(1)
                }
                .buttonStyle(.glassProminent)
                .controlSize(.large)
            } else {
                Text("You're all caught up.")
                    .foregroundStyle(.secondary)
            }
        }
        .padding(32)
    }

    // MARK: Overlay

    private var topBar: some View {
        GlassEffectContainer(spacing: 10) {
            HStack(spacing: 10) {
                Button {
                    dismiss()
                } label: {
                    Image(systemName: "xmark").font(.body.weight(.semibold)).frame(width: 22, height: 22)
                }
                .buttonStyle(.glass)
                .buttonBorderShape(.circle)
                .controlSize(.large)

                VStack(spacing: 1) {
                    Text(session.manga.title).font(.subheadline.weight(.semibold)).lineLimit(1)
                    Text(chapter.displayTitle).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
                .frame(maxWidth: .infinity)
                .glassEffect(.regular, in: .capsule)

                Menu {
                    Picker("Reading Mode", selection: Binding(get: { activeMode }, set: { mode = $0 })) {
                        ForEach(ReadingMode.allCases) { m in
                            Label(m.label, systemImage: m.symbol).tag(m)
                        }
                    }
                    Toggle("Keep Screen Awake", isOn: $keepAwake)
                } label: {
                    Image(systemName: "textformat.size").font(.body.weight(.semibold)).frame(width: 22, height: 22)
                }
                .buttonStyle(.glass)
                .buttonBorderShape(.circle)
                .controlSize(.large)
            }
        }
        .padding(.horizontal)
        .padding(.top, 4)
    }

    private var bottomBar: some View {
        GlassEffectContainer(spacing: 10) {
            HStack(spacing: 10) {
                Button {
                    if let previousChapter { open(previousChapter) }
                } label: {
                    Image(systemName: "backward.end.fill").frame(width: 22, height: 22)
                }
                .buttonStyle(.glass)
                .buttonBorderShape(.circle)
                .controlSize(.large)
                .disabled(previousChapter == nil)

                HStack(spacing: 12) {
                    if pages.count > 1 {
                        Slider(
                            value: Binding(
                                get: { Double(min(current ?? 0, pages.count - 1)) },
                                set: { current = Int($0.rounded()) }),
                            in: 0...Double(pages.count - 1), step: 1)
                        .environment(\.layoutDirection, activeMode == .rightToLeft ? .rightToLeft : .leftToRight)
                    } else {
                        Spacer()
                    }
                    Text("\(min((current ?? 0) + 1, max(pages.count, 1))) / \(pages.count)")
                        .font(.caption.monospacedDigit().weight(.medium))
                        .fixedSize()
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                .glassEffect(.regular, in: .capsule)

                Button {
                    if let nextChapter { open(nextChapter) }
                } label: {
                    Image(systemName: "forward.end.fill").frame(width: 22, height: 22)
                }
                .buttonStyle(.glass)
                .buttonBorderShape(.circle)
                .controlSize(.large)
                .disabled(nextChapter == nil)
            }
        }
        .padding(.horizontal)
        .padding(.bottom, 8)
    }

    // MARK: Behaviour

    private func handleTap(at location: CGPoint, width: CGFloat) {
        guard activeMode.isPaged, !pages.isEmpty else {
            overlay.toggle()
            return
        }
        let third = width / 3
        let index = current ?? 0
        let forward = activeMode == .rightToLeft ? location.x < third : location.x > width - third
        let backward = activeMode == .rightToLeft ? location.x > width - third : location.x < third
        if forward {
            withAnimation(.snappy) { current = min(index + 1, pages.count) }
        } else if backward {
            withAnimation(.snappy) { current = max(index - 1, 0) }
        } else {
            overlay.toggle()
        }
    }

    private func open(_ target: Chapter) {
        pendingStart = 0
        chapter = target
    }

    private func loadChapter() async {
        // A downloaded chapter opens instantly and needs neither the network nor the source.
        if let local = DownloadManager.shared.localPages(mangaKey: session.manga.key, chapterId: chapter.id) {
            error = nil
            headers = [:]
            pages = local
            let start = min(pendingStart, max(local.count - 1, 0))
            current = start
            loading = false
            saveProgress(start)
            return
        }
        guard let source else {
            error = "Source not installed."
            loading = false
            return
        }
        loading = true
        error = nil
        pages = []
        do {
            let loaded: [Page]
            if let ready = preload.take(chapter.id) {
                // The page list was fetched while you were reading the previous chapter.
                loaded = ready.pages
                headers = ready.headers
            } else {
                loaded = try await source.pages(for: session.manga, chapter: chapter)
                if let first = loaded.first, case .remote(let url, _) = first {
                    headers = await source.imageHeaders(for: url)
                }
            }
            pages = loaded
            let start = min(pendingStart, max(loaded.count - 1, 0))
            current = start
            loading = false
            saveProgress(start)
            prefetch(from: start + 1)
        } catch {
            self.error = error.localizedDescription
            loading = false
        }
    }

    private func prefetch(from index: Int) {
        guard index < pages.count else { return }
        let upcoming = Array(pages.dropFirst(index))
        let headers = headers
        Task { await ImageLoader.shared.prefetch(upcoming, headers: headers) }
    }

    /// Near the end of a chapter, fetch the next chapter's page list and its first pages so it opens instantly.
    private func preloadNextChapter() {
        guard let next = nextChapter, let source, !preload.isBusy(next.id) else { return }
        preload.start(next.id)
        let manga = session.manga
        Task {
            do {
                let loaded = try await source.pages(for: manga, chapter: next)
                var nextHeaders: [String: String] = [:]
                if let first = loaded.first, case .remote(let url, _) = first { nextHeaders = await source.imageHeaders(for: url) }
                preload.finish(next.id, pages: loaded, headers: nextHeaders)
                await ImageLoader.shared.warm(loaded, headers: nextHeaders)
            } catch {
                preload.fail(next.id)
            }
        }
    }

    private func saveProgress(_ index: Int) {
        guard !pages.isEmpty else { return }
        let key = "\(session.manga.key)|\(chapter.id)"
        let descriptor = FetchDescriptor<ChapterProgress>(predicate: #Predicate { $0.key == key })
        let record = (try? context.fetch(descriptor).first) ?? {
            let p = ChapterProgress(manga: session.manga, chapter: chapter)
            context.insert(p)
            return p
        }()
        record.page = min(index, pages.count - 1)
        record.pageCount = pages.count
        record.updatedAt = .now
        if index >= pages.count - 1 && !record.completed {
            record.completed = true
            let mangaKey = session.manga.key
            let entries = FetchDescriptor<LibraryEntry>(predicate: #Predicate { $0.key == mangaKey })
            if let entry = try? context.fetch(entries).first {
                entry.unreadCount = max(0, entry.unreadCount - 1)
            }
            if UserDefaults.standard.bool(forKey: "downloads.deleteAfterRead") {
                let id = "\(session.manga.key)|\(chapter.id)"
                // Keep it until the reader moves on, so the open chapter isn't pulled from under it.
                Task { @MainActor in
                    try? await Task.sleep(for: .seconds(30))
                    DownloadManager.shared.delete(id)
                }
            }
        }
        let mangaKey = session.manga.key
        let entries = FetchDescriptor<LibraryEntry>(predicate: #Predicate { $0.key == mangaKey })
        if let entry = try? context.fetch(entries).first { entry.lastReadAt = .now }
    }
}

/// One page, loaded lazily. Paged mode pages can be pinch-zoomed.
struct PageView: View {
    let page: Page
    let index: Int
    let headers: [String: String]
    let zoomable: Bool
    let fit: Bool

    @State private var image: UIImage?
    @State private var failed: String?

    init(page: Page, index: Int, headers: [String: String], zoomable: Bool, fit: Bool) {
        self.page = page
        self.index = index
        self.headers = headers
        self.zoomable = zoomable
        self.fit = fit
        // A page that was prefetched shows on the first frame, with no spinner.
        _image = State(initialValue: ImageLoader.shared.cachedImage(for: page))
    }

    var body: some View {
        Group {
            if let image {
                if zoomable {
                    ZoomableImage(image: image)
                } else {
                    Image(uiImage: image)
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                }
            } else if let failed {
                VStack(spacing: 12) {
                    Image(systemName: "exclamationmark.triangle").font(.title)
                    Text("Page \(index + 1) failed").font(.headline)
                    Text(failed).font(.caption).multilineTextAlignment(.center).foregroundStyle(.secondary)
                    Button("Retry") { Task { await load() } }.buttonStyle(.glass)
                }
                .foregroundStyle(.white)
                .padding()
                .frame(maxWidth: .infinity, minHeight: 300)
            } else {
                VStack(spacing: 10) {
                    ProgressView().tint(.white)
                    Text("\(index + 1)").font(.caption.monospacedDigit()).foregroundStyle(.white.opacity(0.5))
                }
                .frame(maxWidth: .infinity, minHeight: fit ? nil : 500)
                .frame(maxHeight: fit ? .infinity : nil)
            }
        }
        .task(id: page) { await load() }
        .onAppear { if image == nil { image = ImageLoader.shared.cachedImage(for: page) } }
        // Off-screen pages give their pixels back; they come back from the cache when scrolled to again.
        .onDisappear { image = nil }
    }

    private func load() async {
        failed = nil
        if image != nil { return }
        do {
            image = try await ImageLoader.shared.image(for: page, headers: headers)
        } catch {
            failed = error.localizedDescription
        }
    }
}

/// UIScrollView-backed pinch/double-tap zoom. At 1× it lets swipes through to the pager.
struct ZoomableImage: UIViewRepresentable {
    let image: UIImage

    func makeUIView(context: Context) -> ZoomView {
        ZoomView()
    }

    func updateUIView(_ view: ZoomView, context: Context) {
        view.display(image)
    }

    final class ZoomView: UIScrollView, UIScrollViewDelegate {
        private let imageView = UIImageView()

        override init(frame: CGRect) {
            super.init(frame: frame)
            delegate = self
            minimumZoomScale = 1
            maximumZoomScale = 4
            showsHorizontalScrollIndicator = false
            showsVerticalScrollIndicator = false
            contentInsetAdjustmentBehavior = .never
            backgroundColor = .clear
            imageView.contentMode = .scaleAspectFit
            addSubview(imageView)
            let doubleTap = UITapGestureRecognizer(target: self, action: #selector(handleDoubleTap(_:)))
            doubleTap.numberOfTapsRequired = 2
            addGestureRecognizer(doubleTap)
        }

        required init?(coder: NSCoder) { fatalError() }

        func display(_ image: UIImage) {
            if imageView.image !== image {
                imageView.image = image
                zoomScale = 1
                setNeedsLayout()
            }
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            if zoomScale == 1 {
                imageView.frame = bounds
                contentSize = bounds.size
            }
        }

        func viewForZooming(in scrollView: UIScrollView) -> UIView? { imageView }

        @objc private func handleDoubleTap(_ gesture: UITapGestureRecognizer) {
            if zoomScale > 1 {
                setZoomScale(1, animated: true)
            } else {
                let point = gesture.location(in: imageView)
                let size = CGSize(width: bounds.width / 2.5, height: bounds.height / 2.5)
                zoom(to: CGRect(x: point.x - size.width / 2, y: point.y - size.height / 2, width: size.width, height: size.height), animated: true)
            }
        }
    }
}

/// Remembers a next chapter's page list that was fetched ahead of time.
final class NextChapterPreload {
    private var ready: [String: (pages: [Page], headers: [String: String])] = [:]
    private var busy: Set<String> = []

    func isBusy(_ id: String) -> Bool { busy.contains(id) || ready[id] != nil }
    func start(_ id: String) { busy.insert(id) }
    func finish(_ id: String, pages: [Page], headers: [String: String]) {
        busy.remove(id)
        ready[id] = (pages, headers)
    }
    func fail(_ id: String) { busy.remove(id) }
    func take(_ id: String) -> (pages: [Page], headers: [String: String])? { ready.removeValue(forKey: id) }
}
