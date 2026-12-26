import SwiftData
import SwiftUI
import Translation

struct ReaderView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var context
    @Environment(SourceManager.self) private var manager
    @AppStorage("reader.mode") private var defaultMode: ReadingMode = .rightToLeft
    @AppStorage("reader.useSourceMode") private var useSourceMode = true
    @AppStorage("reader.keepAwake") private var keepAwake = true

    /// Moves on to another title when favorites are read one after the other.
    @State private var session: ReaderSession

    @State private var taggingFavorite: FavoriteChapter?
    @State private var choosingCover: FavoriteChapter?
    @AppStorage("reader.pullToNext") private var pullToNext = true
    @AppStorage("reader.followFavorites") private var followFavorites = true
    /// Went on with the title itself after the last favorite.
    @State private var leftFavorites = false
    @State private var pull = PullState()
    @State private var switching: Task<Void, Never>?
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
    /// The slider's page while it is being dragged; the reader jumps there when it is let go.
    @State private var scrub: Double?
    @State private var scrubbing = false
    @State private var lastTouched = Date.distantPast
    /// Finished chapters whose download goes once the reader has moved on.
    @State private var finished: Set<String> = []
    /// Set while Korean text is being translated. Changing it makes the system hand out a new session.
    @State private var translation: TranslationSession.Configuration?
    @State private var translateAhead: Task<Void, Never>?
    private let translator = PageTranslator.shared

    init(session: ReaderSession) {
        _session = State(initialValue: session)
        _chapter = State(initialValue: session.chapter)
        _pendingStart = State(initialValue: session.startPage)
    }

    private var activeMode: ReadingMode {
        mode ?? session.manga.readingMode(default: defaultMode, sourceChooses: useSourceMode)
    }
    private var chapterIndex: Int? { session.chapters.firstIndex { $0.id == chapter.id } }
    /// Chapters are listed newest first, so the "next" chapter has a lower index.
    private var nextChapter: Chapter? { chapterIndex.flatMap { $0 > 0 ? session.chapters[$0 - 1] : nil } }
    private var previousChapter: Chapter? { chapterIndex.flatMap { $0 + 1 < session.chapters.count ? session.chapters[$0 + 1] : nil } }
    /// Two titles can use the same chapter ids.
    private var chapterKey: String { "\(session.manga.key)|\(chapter.id)" }

    // MARK: What comes next

    private enum Step {
        case chapter(Chapter)
        case favorite(Int, ReaderStop)
    }

    private var followsFavorites: Bool { followFavorites && !leftFavorites && !session.queue.isEmpty }

    private var nextStep: Step? {
        guard followsFavorites else { return nextChapter.map { .chapter($0) } }
        let key = chapterKey
        return session.queue.indices.first { $0 > session.queueIndex && session.queue[$0].key != key }
            .map { .favorite($0, session.queue[$0]) }
    }

    private var previousStep: Step? {
        guard followsFavorites else { return previousChapter.map { .chapter($0) } }
        let key = chapterKey
        return session.queue.indices.last { $0 < session.queueIndex && session.queue[$0].key != key }
            .map { .favorite($0, session.queue[$0]) }
    }

    private func title(of step: Step) -> String {
        switch step {
        case .chapter(let chapter): chapter.displayTitle
        case .favorite(_, let stop): "\(stop.manga.title) · \(stop.chapter.displayTitle)"
        }
    }

    private func symbol(of step: Step) -> String {
        if case .favorite = step { "heart.fill" } else { "arrow.forward" }
    }

    /// Off when nothing follows: then the end card says so.
    private var pullsToNext: Bool { pullToNext && nextStep != nil }

    var body: some View {
        surface
            .sheet(item: $taggingFavorite) { EntryTagsSheet(entry: $0) }
            .sheet(item: $choosingCover) { favorite in
                CoverPicker(favorite: favorite, pages: pages, headers: headers, start: pages.isEmpty ? nil : min(current ?? 0, pages.count - 1))
            }
            .onChange(of: followFavorites) { leftFavorites = false }
    }

    private var surface: some View {
        GeometryReader { geo in
            ZStack {
                Color.black.ignoresSafeArea()
                content(size: geo.size)
                    .ignoresSafeArea()
                    .onTapGesture(coordinateSpace: .global) { location in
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
        .task(id: chapterKey) { await loadChapter() }
        .translationTask(translation) { session in await translator.serve(session) }
        .alert("Translation", isPresented: Binding(get: { translator.problem != nil }, set: { if !$0 { translator.problem = nil } }),
               presenting: translator.problem) { _ in
            Button("OK", role: .cancel) {}
        } message: { Text($0) }
        .onChange(of: translator.problem) { _, problem in if problem != nil { setTranslating(false) } }
        .onChange(of: current) { _, newValue in
            // While a new chapter's pages are being laid out there is no position yet, which isn't page 1.
            guard let index = newValue, !pages.isEmpty else { return }
            saveProgress(index)
            prefetch(from: index + 1)
            translatePages(from: index + 1)
            if index >= pages.count - 4 { preloadNextChapter() }
        }
        .onAppear {
            UIApplication.shared.isIdleTimerDisabled = keepAwake
            if translation == nil, translator.titles.contains(session.manga.key) { setTranslating(true) }
        }
        .onChange(of: keepAwake) { _, on in UIApplication.shared.isIdleTimerDisabled = on }
        .onDisappear {
            UIApplication.shared.isIdleTimerDisabled = false
            deleteFinished()
            translateAhead?.cancel()
            switching?.cancel()
            translator.stop()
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
        .modifier(PullToNextModifier(vertical: vertical, enabled: pullsToNext && (current ?? 0) >= pages.count - 1, pull: pull) { finishAndGoOn() })
        .id(chapterKey)
        .scrollIndicators(.hidden)
        .environment(\.layoutDirection, activeMode == .rightToLeft ? .rightToLeft : .leftToRight)
        .overlay(alignment: .bottom) {
            if let step = nextStep, pullToNext {
                PullHint(pull: pull, title: title(of: step), symbol: symbol(of: step), inStrip: false).padding(.bottom, 96)
            }
        }
    }

    @ViewBuilder
    private func pageViews(size: CGSize, zoomable: Bool) -> some View {
        ForEach(pages.indices, id: \.self) { index in
            PageView(page: pages[index], index: index, headers: headers, zoomable: zoomable, fit: true,
                     translating: translation != nil ? session.manga : nil)
                .frame(width: size.width, height: size.height)
                .environment(\.layoutDirection, .leftToRight)
                .id(index)
        }
        if !pullsToNext {
            chapterEndCard
                .frame(width: size.width, height: size.height)
                .environment(\.layoutDirection, .leftToRight)
                .id(pages.count)
        }
    }

    private func webtoon(size: CGSize) -> some View {
        ScrollView(.vertical) {
            LazyVStack(spacing: 0) {
                ForEach(pages.indices, id: \.self) { index in
                    PageView(page: pages[index], index: index, headers: headers, zoomable: false, fit: false,
                             translating: translation != nil ? session.manga : nil)
                        .frame(width: size.width)
                        .id(index)
                }
                stripEnd
                    .frame(width: size.width, height: size.height * 0.6)
                    // A short last page never reaches the top of the screen, so seeing the end card is what counts.
                    .onScrollVisibilityChange(threshold: 0.4) { if $0 { saveProgress(pages.count) } }
                    .id(pages.count)
            }
            .scrollTargetLayout()
        }
        .scrollPosition(id: $current, anchor: .top)
        .modifier(PullToNextModifier(vertical: true, enabled: pullsToNext, pull: pull) { finishAndGoOn() })
        .id(chapterKey)
        .scrollIndicators(.hidden)
    }

    /// The end of a webtoon strip.
    @ViewBuilder
    private var stripEnd: some View {
        if pullsToNext, let step = nextStep {
            VStack(spacing: 18) {
                Text("End of \(chapter.displayTitle)").font(.footnote).foregroundStyle(.white.opacity(0.6)).lineLimit(1)
                PullHint(pull: pull, title: title(of: step), symbol: symbol(of: step), inStrip: true)
            }
            .padding(.horizontal, 32)
        } else {
            chapterEndCard
        }
    }

    private var chapterEndCard: some View {
        VStack(spacing: 16) {
            Text("End of \(chapter.displayTitle)")
                .font(.headline)
                .foregroundStyle(.white)
            if let step = nextStep {
                Button {
                    finishAndGoOn()
                } label: {
                    Label("Next: \(title(of: step))", systemImage: "chevron.forward")
                        .lineLimit(1)
                }
                .buttonStyle(.glassProminent)
                .controlSize(.large)
            } else if followsFavorites {
                Text("That was your last favorite.")
                    .foregroundStyle(.secondary)
                if let next = nextChapter {
                    Button("Continue with \(next.displayTitle)") {
                        saveProgress(pages.count - 1)
                        leftFavorites = true
                        open(next)
                    }
                    .buttonStyle(.glass)
                    .controlSize(.large)
                }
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

                Button {
                    setTranslating(translation == nil)
                } label: {
                    Image(systemName: "translate").font(.body.weight(.semibold)).frame(width: 22, height: 22)
                        .foregroundStyle(translation != nil ? Color.accentColor : Color.primary)
                        .symbolEffect(.pulse, isActive: translation != nil && translator.working > 0)
                }
                .buttonStyle(.glass)
                .buttonBorderShape(.circle)
                .controlSize(.large)
                .accessibilityLabel("Translate Korean to English")
                .accessibilityAddTraits(translation != nil ? .isSelected : [])

                FavoriteLookup(key: chapterKey) { menu(favorite: $0) }
                .buttonStyle(.glass)
                .buttonBorderShape(.circle)
                .controlSize(.large)
            }
        }
        .padding(.horizontal)
        .padding(.top, 4)
    }

    private func menu(favorite: FavoriteChapter?) -> some View {
        Menu {
            favoriteButtons(favorite)
            if !session.queue.isEmpty {
                Toggle("Continue with Next Favorite", systemImage: "heart.text.square", isOn: $followFavorites)
            }
            Toggle("Scroll On to Next Chapter", systemImage: "arrow.down.to.line", isOn: $pullToNext)
            Picker("Reading Mode", selection: Binding(get: { activeMode }, set: { mode = $0 })) {
                ForEach(ReadingMode.allCases) { m in
                    Label(m.label, systemImage: m.symbol).tag(m)
                }
            }
            Toggle("Keep Screen Awake", isOn: $keepAwake)
        } label: {
            Image(systemName: "ellipsis").font(.body.weight(.semibold)).frame(width: 22, height: 22)
        }
    }

    @ViewBuilder
    private func favoriteButtons(_ favorite: FavoriteChapter?) -> some View {
        if let favorite {
            Button("Favorite Tags…", systemImage: "tag") { taggingFavorite = favorite }
            Button("Favorite Cover…", systemImage: "crop") { choosingCover = favorite }
            Button("Remove from Favorites", systemImage: "heart.slash") { context.delete(favorite) }
        } else {
            Button("Add Chapter to Favorites", systemImage: "heart") {
                let favorite = FavoriteChapter(manga: session.manga, chapter: chapter)
                context.insert(favorite)
                taggingFavorite = favorite
            }
        }
    }

    private var bottomBar: some View {
        GlassEffectContainer(spacing: 10) {
            HStack(spacing: 10) {
                Button {
                    if let step = previousStep { open(step) }
                } label: {
                    Image(systemName: "backward.end.fill").frame(width: 22, height: 22)
                }
                .buttonStyle(.glass)
                .buttonBorderShape(.circle)
                .controlSize(.large)
                .disabled(previousStep == nil)

                HStack(spacing: 12) {
                    if pages.count > 1 {
                        Slider(
                            value: Binding(
                                get: { scrub ?? Double(min(current ?? 0, pages.count - 1)) },
                                set: { if scrubbing { scrub = $0 } else { current = Int($0.rounded()) } }),
                            in: 0...Double(pages.count - 1), step: 1
                        ) { editing in
                            // Jumping only once the finger lifts keeps every page in between from being loaded.
                            scrubbing = editing
                            if !editing, let target = scrub {
                                current = Int(target.rounded())
                                scrub = nil
                            }
                        }
                        .environment(\.layoutDirection, activeMode == .rightToLeft ? .rightToLeft : .leftToRight)
                    } else {
                        Spacer()
                    }
                    Text("\(min((scrub.map { Int($0.rounded()) } ?? current ?? 0) + 1, max(pages.count, 1))) / \(pages.count)")
                        .font(.caption.monospacedDigit().weight(.medium))
                        .fixedSize()
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                .glassEffect(.regular, in: .capsule)

                Button {
                    goOn()
                } label: {
                    Image(systemName: "forward.end.fill").frame(width: 22, height: 22)
                }
                .buttonStyle(.glass)
                .buttonBorderShape(.circle)
                .controlSize(.large)
                .disabled(nextStep == nil)
            }
        }
        .padding(.horizontal)
        .padding(.bottom, 8)
    }

    // MARK: Behaviour

    private func setTranslating(_ on: Bool) {
        translateAhead?.cancel()
        if on {
            translator.titles.insert(session.manga.key)
            translator.start()
            translation = PageTranslator.configuration
            translatePages(from: (current ?? 0) + 1)
        } else {
            translator.titles.remove(session.manga.key)
            translator.stop()
            translation = nil
        }
    }

    /// Translates the next pages while this one is being read.
    private func translatePages(from index: Int) {
        guard translation != nil, index < pages.count else { return }
        translateAhead?.cancel()
        let upcoming = Array(pages[index...].prefix(ProcessInfo.processInfo.isLowPowerModeEnabled ? 1 : 3))
        let headers = headers, manga = session.manga
        translateAhead = Task { await translator.translateAhead(upcoming, headers: headers, manga: manga) }
    }

    private func handleTap(at location: CGPoint, width: CGFloat) {
        if translation != nil, BubbleLayer.toggleBubble(at: location) { return }
        guard activeMode.isPaged, !pages.isEmpty else {
            overlay.toggle()
            return
        }
        let third = width / 3
        let index = current ?? 0
        let forward = activeMode == .rightToLeft ? location.x < third : location.x > width - third
        let backward = activeMode == .rightToLeft ? location.x > width - third : location.x < third
        if forward {
            if pullsToNext, index >= pages.count - 1 { return goOn() }
            withAnimation(.snappy) { current = min(index + 1, pages.count) }
        } else if backward {
            withAnimation(.snappy) { current = max(index - 1, 0) }
        } else {
            overlay.toggle()
        }
    }

    /// From the end of a chapter. A short last page may never have been the one at the top of the screen.
    private func finishAndGoOn() {
        saveProgress(pages.count - 1)
        goOn()
    }

    private func goOn() {
        if let step = nextStep { open(step) }
    }

    private func open(_ step: Step) {
        switch step {
        case .chapter(let chapter): open(chapter)
        case .favorite(let index, let stop): open(stop, at: index)
        }
    }

    private func open(_ target: Chapter) {
        guard target.id != chapter.id else { return }
        switching?.cancel()
        leaveChapter()
        pendingStart = savedPage("\(session.manga.key)|\(target.id)")
        chapter = target
        deleteFinished()
    }

    /// Nothing of the old chapter may be left when the new one starts, or its page would be saved for the wrong one.
    private func leaveChapter() {
        loading = true
        error = nil
        pages = []
        current = nil
        scrub = nil
        pendingStart = 0
        pull.progress = 0
    }

    /// Where a chapter was left. One that was finished starts over.
    private func savedPage(_ key: String) -> Int {
        let descriptor = FetchDescriptor<ChapterProgress>(predicate: #Predicate { $0.key == key && !$0.completed })
        return (try? context.fetch(descriptor).first?.page) ?? 0
    }

    /// Goes on to another favorite, usually of another title.
    private func open(_ stop: ReaderStop, at index: Int) {
        leaveChapter()
        pendingStart = savedPage(stop.key)
        session.queueIndex = index
        switching?.cancel()
        switching = Task {
            let found = await ChapterPages.place(stop.chapter, mangaKey: stop.manga.key)
            guard !Task.isCancelled else { return }
            let sameTitle = session.manga.key == stop.manga.key
            session.manga = stop.manga
            session.chapters = found.chapters
            chapter = found.chapter
            deleteFinished()
            guard !sameTitle else { return }
            // Reading mode and translation belong to a title.
            mode = nil
            lastTouched = .distantPast
            let translate = translator.titles.contains(stop.manga.key)
            if translate, translation == nil {
                setTranslating(true)
            } else if !translate, translation != nil {
                translateAhead?.cancel()
                translator.stop()
                translation = nil
            }
        }
    }

    private func loadChapter() async {
        let target = chapter, manga = session.manga, key = chapterKey
        // A slow answer for a chapter that is no longer open is dropped.
        func stale() -> Bool { Task.isCancelled || chapterKey != key }

        // A downloaded chapter opens instantly and needs neither the network nor the source.
        if let local = DownloadManager.shared.localPages(mangaKey: session.manga.key, chapterId: target.id) {
            headers = [:]
            show(local)
            return
        }
        loading = true
        error = nil
        pages = []
        do {
            // The page list may have been fetched while you were reading the previous chapter.
            let ready = preload.take(key)
            let loaded = if let ready { ready } else { try await ChapterPages.load(manga: manga, chapter: target, manager: manager) }
            guard !stale() else { return }
            headers = loaded.headers
            show(loaded.pages)
        } catch {
            guard !stale() else { return }
            self.error = error.localizedDescription
            loading = false
        }
    }

    private func show(_ loaded: [Page]) {
        error = nil
        pages = loaded
        let start = min(pendingStart, max(loaded.count - 1, 0))
        current = start
        loading = false
        saveProgress(start)
        prefetch(from: start + 1)
        translatePages(from: start + 1)
        if start >= loaded.count - 4 { preloadNextChapter() }
    }

    /// Removes the downloads of chapters that were finished and left ("Delete After Reading").
    private func deleteFinished() {
        for id in finished { DownloadManager.shared.delete(id) }
        finished = []
    }

    private func prefetch(from index: Int) {
        guard index < pages.count else { return }
        let upcoming = Array(pages[index...].prefix(10))
        let headers = headers
        Task { await ImageLoader.shared.prefetch(upcoming, headers: headers) }
    }

    /// Near the end of a chapter, fetch the next chapter's page list and its first pages so it opens instantly.
    private func preloadNextChapter() {
        guard let step = nextStep else { return }
        let manga: Manga, next: Chapter
        switch step {
        case .chapter(let chapter): (manga, next) = (session.manga, chapter)
        case .favorite(_, let stop): (manga, next) = (stop.manga, stop.chapter)
        }
        let key = "\(manga.key)|\(next.id)"
        guard !preload.isBusy(key), !DownloadManager.shared.isDownloaded(manga, next) else { return }
        preload.start(key)
        Task {
            do {
                let loaded = try await ChapterPages.load(manga: manga, chapter: next, manager: manager)
                preload.finish(key, pages: loaded.pages, headers: loaded.headers)
                await ImageLoader.shared.warm(loaded.pages, headers: loaded.headers)
            } catch {
                preload.fail(key)
            }
        }
    }

    private func saveProgress(_ index: Int) {
        guard !pages.isEmpty else { return }
        let key = chapterKey
        let descriptor = FetchDescriptor<ChapterProgress>(predicate: #Predicate { $0.key == key })
        let record = (try? context.fetch(descriptor).first) ?? {
            let p = ChapterProgress(manga: session.manga, chapter: chapter)
            context.insert(p)
            return p
        }()
        let page = min(index, pages.count - 1)
        if record.page != page { record.page = page }
        if record.pageCount != pages.count { record.pageCount = pages.count }
        record.updatedAt = .now

        let justFinished = index >= pages.count - 1 && !record.completed
        // Changing the library entry makes the library screen rebuild, so it isn't done on every page turn.
        guard justFinished || Date.now.timeIntervalSince(lastTouched) > 60 else { return }
        lastTouched = .now
        let mangaKey = session.manga.key
        let entry = try? context.fetch(FetchDescriptor<LibraryEntry>(predicate: #Predicate { $0.key == mangaKey })).first
        entry?.lastReadAt = .now
        if justFinished {
            record.completed = true
            if let entry { entry.unreadCount = max(0, entry.unreadCount - 1) }
            // Kept until the reader moves on, so the open chapter isn't pulled from under it.
            if UserDefaults.standard.bool(forKey: "downloads.deleteAfterRead") { finished.insert(key) }
        }
    }
}

/// Finds the favorite of one chapter. Asking only for that one keeps every other favorite's cover out of memory while reading.
private struct FavoriteLookup<Content: View>: View {
    @Query private var matches: [FavoriteChapter]
    private let content: (FavoriteChapter?) -> Content

    init(key: String, @ViewBuilder content: @escaping (FavoriteChapter?) -> Content) {
        _matches = Query(filter: #Predicate<FavoriteChapter> { $0.key == key })
        self.content = content
    }

    var body: some View { content(matches.first) }
}

/// One page, loaded lazily. Paged mode pages can be pinch-zoomed.
struct PageView: View {
    let page: Page
    let index: Int
    let headers: [String: String]
    let zoomable: Bool
    let fit: Bool
    /// The title, while its pages are being translated.
    let translating: Manga?

    @State private var image: UIImage?
    @State private var bubbles: [TranslatedBubble] = []
    @State private var failed: String?

    init(page: Page, index: Int, headers: [String: String], zoomable: Bool, fit: Bool, translating: Manga? = nil) {
        self.page = page
        self.index = index
        self.headers = headers
        self.zoomable = zoomable
        self.fit = fit
        self.translating = translating
        // A page that was prefetched shows on the first frame, with no spinner.
        _image = State(initialValue: ImageLoader.shared.cachedImage(for: page))
        if translating != nil { _bubbles = State(initialValue: TranslationStore.peek(ImageLoader.cacheKey(page)) ?? []) }
    }

    private struct TranslationKey: Equatable {
        var page: Page
        var ready: Bool
    }

    private var shownBubbles: [TranslatedBubble] { translating == nil ? [] : bubbles }

    var body: some View {
        Group {
            if let image {
                if zoomable {
                    ZoomableImage(image: image, bubbles: shownBubbles)
                } else {
                    Image(uiImage: image)
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                        .overlay {
                            if !shownBubbles.isEmpty { BubbleOverlay(bubbles: shownBubbles, imageSize: image.size) }
                        }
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
            } else if !fit, let ratio = ImageLoader.aspectRatio(of: page) {
                // A page seen before keeps its height, so the strip doesn't jump when scrolling back.
                Color.clear.aspectRatio(ratio, contentMode: .fit).overlay { spinner }
            } else {
                spinner
                    .frame(maxWidth: .infinity, minHeight: fit ? nil : 500)
                    .frame(maxHeight: fit ? .infinity : nil)
            }
        }
        .task(id: page) { await load() }
        .task(id: TranslationKey(page: page, ready: translating != nil && image != nil)) { await translate() }
        .onAppear { if image == nil { image = ImageLoader.shared.cachedImage(for: page) } }
        // Off-screen pages give their pixels back; they come back from the cache when scrolled to again.
        .onDisappear { image = nil }
    }

    private var spinner: some View {
        VStack(spacing: 10) {
            ProgressView().tint(.white)
            Text("\(index + 1)").font(.caption.monospacedDigit()).foregroundStyle(.white.opacity(0.5))
        }
    }

    private func translate() async {
        guard let translating, let image else { return }
        // Trouble is reported once, by the reader, not on every page.
        guard let found = try? await PageTranslator.shared.bubbles(for: page, image: image, manga: translating) else { return }
        if !Task.isCancelled { bubbles = found }
    }

    private func load() async {
        failed = nil
        if image != nil { return }
        do {
            let loaded = try await ImageLoader.shared.image(for: page, headers: headers)
            // Scrolled away in the meantime: it stays in the cache, not in the view.
            if !Task.isCancelled { image = loaded }
        } catch {
            guard !Task.isCancelled else { return }
            failed = error.localizedDescription
        }
    }
}

/// UIScrollView-backed pinch/double-tap zoom. At 1× it lets swipes through to the pager.
struct ZoomableImage: UIViewRepresentable {
    let image: UIImage
    var bubbles: [TranslatedBubble] = []

    func makeUIView(context: Context) -> ZoomView {
        ZoomView()
    }

    func updateUIView(_ view: ZoomView, context: Context) {
        view.display(image, bubbles: bubbles)
    }

    final class ZoomView: UIScrollView, UIScrollViewDelegate {
        private let imageView = UIImageView()
        private let bubbleLayer = BubbleLayer()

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
            // Inside the picture, so it zooms along.
            imageView.addSubview(bubbleLayer)
            let doubleTap = UITapGestureRecognizer(target: self, action: #selector(handleDoubleTap(_:)))
            doubleTap.numberOfTapsRequired = 2
            addGestureRecognizer(doubleTap)
        }

        required init?(coder: NSCoder) { fatalError() }

        func display(_ image: UIImage, bubbles: [TranslatedBubble]) {
            bubbleLayer.display(bubbles, imageSize: image.size)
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
                bubbleLayer.frame = imageView.bounds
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
