import SwiftData
import SwiftUI
import Translation

struct ReaderView: View {
    @Environment(\.dismiss) var dismiss
    @Environment(\.modelContext) var context
    @Environment(\.scenePhase) var scenePhase
    @Environment(SourceManager.self) var manager
    @AppStorage("reader.mode") var defaultMode: ReadingMode = .rightToLeft
    @AppStorage("reader.useSourceMode") var useSourceMode = true
    @AppStorage("reader.keepAwake") var keepAwake = true

    /// Moves on to another title when favorites are read one after the other.
    @State var session: ReaderSession

    @State var taggingFavorite: FavoriteChapter?
    @State var choosingCover: FavoriteChapter?
    @AppStorage("reader.pullToNext") var pullToNext = true
    @AppStorage("reader.followFavorites") var followFavorites = true
    /// Went on with the title itself after the last favorite.
    @State var leftFavorites = false
    @State var pull = PullState()
    @AppStorage("reader.dimming") var dimming = 0.0
    @AppStorage("reader.cropBorders") var cropBorders = false
    @AppStorage("reader.scrollSpeed") var scrollSpeed = 3.0
    @AppStorage("reader.stripTaps") var stripTaps = true
    @AppStorage(PrivateReading.key) var privately = false
    @State var strip = StripControl()
    @State var autoScrolling = false
    @State var showingOptions = false
    @State var showingChapters = false
    /// A tap in the middle that may still become a double tap.
    @State var middleTap: Task<Void, Never>?
    @State var clock = ReadingClock()
    /// The page reached but not yet written down. Writing redraws the screens behind the reader, so it waits for a pause.
    @State var unsaved: Int?
    @State var saver: Task<Void, Never>?
    @State var switching: Task<Void, Never>?
    @State var chapter: Chapter
    /// The name given to this title in the library.
    @State var givenTitle: String?
    @State var unfavoriting: FavoriteChapter?
    @State var pages: [Page] = []
    @State var current: Int? = 0
    @State var loading = true
    @State var error: String?
    @State var overlay = true
    @State var mode: ReadingMode?
    @State var headers: [String: String] = [:]
    @State var pendingStart: Int
    @State var preload = NextChapterPreload()
    /// The slider's page while it is being dragged; the reader jumps there when it is let go.
    @State var scrub: Double?
    @State var scrubbing = false
    @State var lastTouched = Date.distantPast
    /// Finished chapters whose download goes once the reader has moved on.
    @State var finished: Set<String> = []
    /// Set while Korean text is being translated. Changing it makes the system hand out a new session.
    @State var translation: TranslationSession.Configuration?
    @State var translateAhead: Task<Void, Never>?
    /// What this title's pages are written in, as far as known.
    @State var language: PageLanguage?
    @State var choosingLanguage = false
    let translator = PageTranslator.shared

    init(session: ReaderSession) {
        _session = State(initialValue: session)
        _chapter = State(initialValue: session.chapter)
        _pendingStart = State(initialValue: session.startPage)
    }

    var automaticMode: ReadingMode { session.manga.readingMode(default: defaultMode, sourceChooses: useSourceMode) }
    var activeMode: ReadingMode { mode ?? automaticMode }
    /// Not for a strip, where pages of different widths would no longer line up.
    var crops: Bool { cropBorders && activeMode != .webtoon }
    var pageTranslation: PageTranslation? {
        translation == nil ? nil : PageTranslation(manga: session.manga, language: translator.language)
    }
    var chapterIndex: Int? { session.chapters.firstIndex { $0.id == chapter.id } }
    /// Chapters are listed newest first, so the "next" chapter has a lower index.
    var nextChapter: Chapter? { chapterIndex.flatMap { session.chapters.neighbour(of: $0, step: -1) } }
    var previousChapter: Chapter? { chapterIndex.flatMap { session.chapters.neighbour(of: $0, step: 1) } }
    /// Two titles can use the same chapter ids.
    var chapterKey: String { "\(session.manga.key)|\(chapter.id)" }

    // MARK: What comes next

    enum Step {
        case chapter(Chapter)
        case favorite(Int, ReaderStop)
    }

    var followsFavorites: Bool { followFavorites && !leftFavorites && !session.queue.isEmpty }

    var nextStep: Step? {
        guard followsFavorites else { return nextChapter.map { .chapter($0) } }
        let key = chapterKey
        return session.queue.indices.first { $0 > session.queueIndex && session.queue[$0].key != key }
            .map { .favorite($0, session.queue[$0]) }
    }

    var previousStep: Step? {
        guard followsFavorites else { return previousChapter.map { .chapter($0) } }
        let key = chapterKey
        return session.queue.indices.last { $0 < session.queueIndex && session.queue[$0].key != key }
            .map { .favorite($0, session.queue[$0]) }
    }

    func title(of step: Step) -> String {
        switch step {
        case .chapter(let chapter): chapter.displayTitle
        case .favorite(_, let stop): "\(name(of: stop.manga)) · \(stop.chapter.displayTitle)"
        }
    }

    /// A title renamed in the library goes by that name.
    private func name(of manga: Manga) -> String {
        let key = manga.key
        return (try? context.fetch(FetchDescriptor<LibraryEntry>(predicate: #Predicate { $0.key == key })).first)?.customTitle ?? manga.title
    }

    func symbol(of step: Step) -> String {
        if case .favorite = step { "heart.fill" } else { "arrow.forward" }
    }

    /// Off when nothing follows: then the end card says so.
    var pullsToNext: Bool { pullToNext && nextStep != nil }

    var body: some View {
        scrollingItself
            .sheet(item: $taggingFavorite) { EntryTagsSheet(entry: $0) }
            .confirmsRemovingFavorite($unfavoriting)
            .sheet(item: $choosingCover) { favorite in
                CoverPicker(favorite: favorite, pages: pages, headers: headers, start: pages.isEmpty ? nil : min(current ?? 0, pages.count - 1))
            }
            .onChange(of: followFavorites) { leftFavorites = false }
            .sheet(isPresented: $showingOptions) {
                ReaderOptions(mode: Binding(get: { mode }, set: { choose($0) }), automatic: automaticMode,
                              isStrip: activeMode == .webtoon, title: givenTitle ?? session.manga.title)
            }
            .sheet(isPresented: $showingChapters) {
                ReaderChapterList(mangaKey: session.manga.key, chapters: session.chapters, current: chapter.id) { target in
                    leftFavorites = true
                    open(target)
                }
            }
            .confirmationDialog("Translate From", isPresented: $choosingLanguage, titleVisibility: .visible) {
                ForEach(PageLanguage.allCases) { choice in Button(choice.label) { translate(from: choice) } }
            } message: {
                Text("Which language is this title in? It is translated into English.")
            }
    }

    /// Leaving the app, and scrolling or turning pages by itself.
    var scrollingItself: some View {
        surface
            .onChange(of: scenePhase) { _, phase in
                guard phase != .active else { return }
                clock.rest()
                flushProgress()
                // The app saves the encrypted library at the same moment, maybe before this page was in it.
                if phase == .background { Vault.shared.flushNow() } else { Vault.shared.flushSoon() }
            }
            .onChange(of: autoScrolling && !overlay && !showingOptions && !showingChapters, initial: true) { _, runs in
                if runs, activeMode == .webtoon { strip.startScrolling() } else { strip.stopScrolling() }
            }
            .onChange(of: scrollSpeed, initial: true) { strip.speed = ScrollSpeed.points(scrollSpeed) }
            .task(id: AutoTurn(on: autoScrolling && !overlay && !showingOptions && !showingChapters && activeMode.isPaged && !loading,
                               page: current, speed: scrollSpeed)) { await turnAutomatically() }
    }

    var screen: some View {
        GeometryReader { geo in
            ZStack {
                Color.black.ignoresSafeArea()
                content(size: geo.size)
                    .ignoresSafeArea()
                    .onTapGesture(coordinateSpace: .global) { location in
                        handleTap(at: location, size: CGSize(width: geo.size.width, height: geo.size.height + geo.safeAreaInsets.top + geo.safeAreaInsets.bottom))
                    }
                Color.black.opacity(dimming).ignoresSafeArea().allowsHitTesting(false)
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
        .onChange(of: translator.problem) { _, problem in if problem != nil { stopTranslating() } }
    }

    /// Follows the page being read, from opening the reader to closing it.
    var surface: some View {
        screen
        .onChange(of: current) { _, newValue in
            // While a new chapter's pages are being laid out there is no position yet, which isn't page 1.
            guard let index = newValue, !pages.isEmpty else { return }
            turned(to: index)
            prefetch(from: index + 1)
            translatePages(from: index + 1)
            if index >= pages.count - 4 { preloadNextChapter() }
        }
        .onAppear {
            UIApplication.shared.isIdleTimerDisabled = keepAwake
            strip.onEnd = { endOfStrip() }
            readTitleSettings()
            if translation == nil, let saved = translator.titles[session.manga.key] { translate(from: saved) }
        }
        .onChange(of: keepAwake || autoScrolling) { _, on in UIApplication.shared.isIdleTimerDisabled = on }
        .onDisappear {
            UIApplication.shared.isIdleTimerDisabled = false
            strip.stopScrolling()
            middleTap?.cancel()
            clock.rest()
            flushProgress()
            deleteFinished()
            translateAhead?.cancel()
            switching?.cancel()
            translator.stop()
            Task { await ImageLoader.shared.cancelPrefetch() }
        }
    }

    // MARK: Content

    @ViewBuilder
    func content(size: CGSize) -> some View {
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

    func paged(size: CGSize) -> some View {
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
    func pageViews(size: CGSize, zoomable: Bool) -> some View {
        ForEach(pages.indices, id: \.self) { index in
            PageView(page: pages[index], index: index, headers: headers, zoomable: zoomable, fit: true,
                     cropped: crops, translating: pageTranslation)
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

    func webtoon(size: CGSize) -> some View {
        ScrollView(.vertical) {
            LazyVStack(spacing: 0) {
                ForEach(pages.indices, id: \.self) { index in
                    PageView(page: pages[index], index: index, headers: headers, zoomable: false, fit: false,
                             translating: pageTranslation, loading: { strip.page(index, isLoading: $0) })
                        .frame(width: size.width)
                        .onScrollVisibilityChange(threshold: 0.001) { strip.page(index, isVisible: $0) }
                        .onDisappear { strip.page(index, isVisible: false) }
                        .id(index)
                }
                stripEnd
                    .frame(width: size.width, height: size.height * 0.6)
                    // A short last page never reaches the top of the screen, so seeing the end card is what counts.
                    .onScrollVisibilityChange(threshold: 0.4) { if $0 { saveProgress(pages.count) } }
                    .id(pages.count)
            }
            .scrollTargetLayout()
            .background { ScrollFinder(control: strip) }
        }
        .scrollPosition(id: $current, anchor: .top)
        .modifier(StripPull(strip: strip, enabled: pullsToNext, pull: pull) { finishAndGoOn() })
        .id(chapterKey)
        .scrollIndicators(.hidden)
        .modifier(StripZoom(control: strip, size: size))
    }

    /// The end of a webtoon strip.
    @ViewBuilder
    var stripEnd: some View {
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

    var chapterEndCard: some View {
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

    // MARK: Behaviour

    /// What was chosen for this title before, or what its source says.
    func readTitleSettings() {
        let settings = TitleSettings.find(session.manga.key, in: context)
        let key = session.manga.key
        givenTitle = (try? context.fetch(FetchDescriptor<LibraryEntry>(predicate: #Predicate { $0.key == key })).first)?.customTitle
        mode = settings?.mode
        language = settings?.pageLanguage ?? PageLanguage.guess(
            chapter: chapter, source: manager.source(id: session.manga.sourceId)?.info.language, tags: session.manga.tags)
    }

    func choose(_ new: ReadingMode?) {
        mode = new
        strip.reset()
        if !privately { TitleSettings.edit(session.manga, in: context) { $0.mode = new } }
    }

    func translate(from new: PageLanguage) {
        translateAhead?.cancel()
        if translation != nil { translator.stop() }
        if language != new {
            language = new
            if !privately { TitleSettings.edit(session.manga, in: context) { $0.pageLanguage = new } }
        }
        translator.titles[session.manga.key] = new
        translator.start(new)
        translation = PageTranslator.configuration(new)
        translatePages(from: (current ?? 0) + 1)
    }

    func stopTranslating() {
        translateAhead?.cancel()
        translator.titles[session.manga.key] = nil
        translator.stop()
        translation = nil
    }

    /// Translates the next pages while this one is being read.
    func translatePages(from index: Int) {
        guard translation != nil, index < pages.count, let language else { return }
        translateAhead?.cancel()
        let upcoming = Array(pages[index...].prefix(ProcessInfo.processInfo.isLowPowerModeEnabled ? 1 : 3))
        let headers = headers, manga = session.manga, cropped = crops
        translateAhead = Task {
            await translator.translateAhead(upcoming, headers: headers, manga: manga, language: language, cropped: cropped)
        }
    }

    func handleTap(at location: CGPoint, size: CGSize) {
        if translation != nil, BubbleLayer.toggleBubble(at: location) { return }
        guard !pages.isEmpty else {
            overlay.toggle()
            return
        }
        guard activeMode.isPaged else {
            if stripTaps, !autoScrolling, location.y < size.height * 0.22 {
                strip.step(forward: false)
            } else if stripTaps, !autoScrolling, location.y > size.height * 0.78 {
                strip.step(forward: true)
            } else {
                tapMiddle { strip.toggleZoom(at: location.x, size: size) }
            }
            return
        }
        // Pages are turned at the first tap, without waiting for a second. Zooming by double tap is for the middle,
        // and for anywhere once a page is zoomed in.
        guard !ZoomableImage.ZoomView.isZoomed else { return tapMiddle {} }
        let width = size.width, third = width / 3
        let index = current ?? 0
        let forward = activeMode == .rightToLeft ? location.x < third : location.x > width - third
        let backward = activeMode == .rightToLeft ? location.x > width - third : location.x < third
        if forward {
            if pullsToNext, index >= pages.count - 1 { return goOn() }
            withAnimation(.snappy) { current = min(index + 1, pages.count) }
        } else if backward {
            withAnimation(.snappy) { current = max(index - 1, 0) }
        } else {
            tapMiddle {}
        }
    }

    /// One tap shows or hides the bars, once it is clear that no second one follows. A page zooms by itself.
    func tapMiddle(twice: () -> Void) {
        if let middleTap {
            middleTap.cancel()
            self.middleTap = nil
            twice()
            return
        }
        middleTap = Task {
            try? await Task.sleep(for: .milliseconds(260))
            guard !Task.isCancelled else { return }
            middleTap = nil
            overlay.toggle()
        }
    }

    // MARK: Scrolling by itself

    private struct AutoTurn: Equatable {
        var on: Bool
        var page: Int?
        var speed: Double
    }

    func turnAutomatically() async {
        guard autoScrolling, !overlay, !showingOptions, !showingChapters, activeMode.isPaged, !loading, !pages.isEmpty else { return }
        try? await Task.sleep(for: .seconds(ScrollSpeed.secondsPerPage(scrollSpeed)))
        // A page that hasn't arrived isn't turned past: it gets its time once it is there. Not for ever, though.
        for _ in 0..<60 {
            guard !Task.isCancelled, let index = current, pages.indices.contains(index),
                  ImageLoader.shared.cachedImage(for: pages[index], cropped: crops) == nil else { break }
            try? await Task.sleep(for: .milliseconds(500))
            if ImageLoader.shared.cachedImage(for: pages[index], cropped: crops) != nil {
                try? await Task.sleep(for: .seconds(ScrollSpeed.secondsPerPage(scrollSpeed)))
                break
            }
        }
        guard !Task.isCancelled else { return }
        let next = (current ?? 0) + 1
        if next < pages.count {
            withAnimation(.smooth(duration: 0.35)) { current = next }
        } else {
            endOfStrip()
        }
    }

    /// Goes on to the next chapter, unless that is turned off or there is none.
    func endOfStrip() {
        guard autoScrolling, !loading else { return }
        if pullsToNext { return finishAndGoOn() }
        saveProgress(pages.count - 1)
        autoScrolling = false
        overlay = true
    }

    /// From the end of a chapter. A short last page may never have been the one at the top of the screen.
    func finishAndGoOn() {
        saveProgress(pages.count - 1)
        goOn()
    }

    func goOn() {
        if let step = nextStep { open(step) }
    }

    func open(_ step: Step) {
        switch step {
        case .chapter(let chapter): open(chapter)
        case .favorite(let index, let stop): open(stop, at: index)
        }
    }

    func open(_ target: Chapter) {
        guard target.id != chapter.id else { return }
        switching?.cancel()
        leaveChapter()
        pendingStart = savedPage("\(session.manga.key)|\(target.id)")
        chapter = target
        deleteFinished()
    }

    /// Nothing of the old chapter may be left when the new one starts, or its page would be saved for the wrong one.
    func leaveChapter() {
        clock.rest()
        flushProgress()
        strip.reset()
        strip.forgetPages()
        loading = true
        error = nil
        pages = []
        current = nil
        scrub = nil
        pendingStart = 0
        pull.progress = 0
    }

    /// Where a chapter was left. One that was finished starts over.
    func savedPage(_ key: String) -> Int {
        let descriptor = FetchDescriptor<ChapterProgress>(predicate: #Predicate { $0.key == key && !$0.completed })
        return (try? context.fetch(descriptor).first?.page) ?? 0
    }

    /// Goes on to another favorite, usually of another title.
    func open(_ stop: ReaderStop, at index: Int) {
        leaveChapter()
        pendingStart = savedPage(stop.key)
        session.queueIndex = index
        switching?.cancel()
        let hidden = TitleSettings.find(stop.manga.key, in: context)?.hiddenGroups ?? []
        switching = Task {
            let found = await ChapterPages.place(stop.chapter, mangaKey: stop.manga.key, hidden: hidden)
            guard !Task.isCancelled else { return }
            let sameTitle = session.manga.key == stop.manga.key
            session.manga = stop.manga
            session.chapters = found.chapters
            chapter = found.chapter
            deleteFinished()
            guard !sameTitle else { return }
            // Reading mode and translation belong to a title.
            readTitleSettings()
            lastTouched = .distantPast
            if let saved = translator.titles[stop.manga.key] {
                if translation == nil || translator.language != saved { translate(from: saved) }
            } else if translation != nil {
                translateAhead?.cancel()
                translator.stop()
                translation = nil
            }
        }
    }

    func loadChapter() async {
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

    func show(_ loaded: [Page]) {
        error = nil
        pages = loaded
        var start = pendingStart
        // The chapter was split into another number of pages where it was read before (in another source).
        if start > 0, let record = record(chapterKey), !record.completed, record.page == start, record.pageCount > 0,
           record.pageCount != loaded.count {
            start = start * loaded.count / record.pageCount
        }
        start = min(start, max(loaded.count - 1, 0))
        current = start
        loading = false
        if !privately { clock.turned(to: start, of: chapterKey) }
        saveProgress(start)
        prefetch(from: start + 1)
        translatePages(from: start + 1)
        if start >= loaded.count - 4 { preloadNextChapter() }
    }

    /// Removes the downloads of chapters that were finished and left ("Delete After Reading").
    func deleteFinished() {
        for id in finished { DownloadManager.shared.delete(id) }
        finished = []
    }

    func prefetch(from index: Int) {
        guard index < pages.count else { return }
        let upcoming = Array(pages[index...].prefix(10))
        let headers = headers, cropped = crops
        Task { await ImageLoader.shared.prefetch(upcoming, headers: headers, cropped: cropped) }
    }

    /// Near the end of a chapter, fetch the next chapter's page list and its first pages so it opens instantly.
    func preloadNextChapter() {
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

    func record(_ key: String) -> ChapterProgress? {
        try? context.fetch(FetchDescriptor<ChapterProgress>(predicate: #Predicate { $0.key == key })).first
    }

    /// A page is on screen. It is written down once it stays there for a moment, or when the chapter is left.
    func turned(to index: Int) {
        guard !pages.isEmpty else { return }
        if !privately { clock.turned(to: min(index, pages.count - 1), of: chapterKey) }
        guard index < pages.count - 1 else { return saveProgress(index) }
        unsaved = index
        saver?.cancel()
        saver = Task {
            try? await Task.sleep(for: .seconds(1.5))
            if !Task.isCancelled { flushProgress() }
        }
    }

    func readByAnotherGroup() -> Bool {
        let copies = Set(session.chapters.filter { $0.isCopy(of: chapter) }.map { "\(session.manga.key)|\($0.id)" })
        return copies.contains { record($0)?.completed == true }
    }

    func flushProgress() {
        if let unsaved { saveProgress(unsaved) } else if !privately { clock.save(in: context) }
    }

    func saveProgress(_ index: Int) {
        saver?.cancel()
        unsaved = nil
        guard !pages.isEmpty, !privately else { return }
        let key = chapterKey
        if index >= pages.count - 1 { clock.finished(key) }
        clock.save(in: context)
        let record = record(key) ?? {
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
            if let entry, !readByAnotherGroup() { entry.unreadCount = max(0, entry.unreadCount - 1) }
            // Kept until the reader moves on, so the open chapter isn't pulled from under it.
            if UserDefaults.standard.bool(forKey: "downloads.deleteAfterRead") { finished.insert(key) }
        }
    }
}

/// Finds the favorite of one chapter. Asking only for that one keeps every other favorite's cover out of memory while reading.
struct FavoriteLookup<Content: View>: View {
    @Query var matches: [FavoriteChapter]
    let content: (FavoriteChapter?) -> Content

    init(key: String, @ViewBuilder content: @escaping (FavoriteChapter?) -> Content) {
        _matches = Query(filter: #Predicate<FavoriteChapter> { $0.key == key })
        self.content = content
    }

    var body: some View { content(matches.first) }
}

/// Pulling a strip on to the next chapter, which a zoomed strip doesn't do: there the end is also where one looks around.
private struct StripPull: ViewModifier {
    let strip: StripControl
    let enabled: Bool
    let pull: PullState
    let action: () -> Void

    func body(content: Content) -> some View {
        content.modifier(PullToNextModifier(vertical: true, enabled: enabled && !strip.isZoomed, pull: pull, action: action))
    }
}
