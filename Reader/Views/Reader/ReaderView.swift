import SwiftData
import SwiftUI
import Translation

struct ReaderView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var context
    @Environment(\.scenePhase) private var scenePhase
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
    @AppStorage("reader.dimming") private var dimming = 0.0
    @AppStorage("reader.cropBorders") private var cropBorders = false
    @AppStorage("reader.scrollSpeed") private var scrollSpeed = 3.0
    @AppStorage("reader.stripTaps") private var stripTaps = true
    @AppStorage(PrivateReading.key) private var privately = false
    @State private var strip = StripControl()
    @State private var autoScrolling = false
    @State private var showingOptions = false
    @State private var showingChapters = false
    /// A tap in the middle that may still become a double tap.
    @State private var middleTap: Task<Void, Never>?
    @State private var clock = ReadingClock()
    /// The page reached but not yet written down. Writing redraws the screens behind the reader, so it waits for a pause.
    @State private var unsaved: Int?
    @State private var saver: Task<Void, Never>?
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
    /// What this title's pages are written in, as far as known.
    @State private var language: PageLanguage?
    @State private var choosingLanguage = false
    private let translator = PageTranslator.shared

    init(session: ReaderSession) {
        _session = State(initialValue: session)
        _chapter = State(initialValue: session.chapter)
        _pendingStart = State(initialValue: session.startPage)
    }

    private var automaticMode: ReadingMode { session.manga.readingMode(default: defaultMode, sourceChooses: useSourceMode) }
    private var activeMode: ReadingMode { mode ?? automaticMode }
    /// Not for a strip, where pages of different widths would no longer line up.
    private var crops: Bool { cropBorders && activeMode != .webtoon }
    private var pageTranslation: PageTranslation? {
        translation == nil ? nil : PageTranslation(manga: session.manga, language: translator.language)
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
        scrollingItself
            .sheet(item: $taggingFavorite) { EntryTagsSheet(entry: $0) }
            .sheet(item: $choosingCover) { favorite in
                CoverPicker(favorite: favorite, pages: pages, headers: headers, start: pages.isEmpty ? nil : min(current ?? 0, pages.count - 1))
            }
            .onChange(of: followFavorites) { leftFavorites = false }
            .sheet(isPresented: $showingOptions) {
                ReaderOptions(mode: Binding(get: { mode }, set: { choose($0) }), automatic: automaticMode,
                              isStrip: activeMode == .webtoon, title: session.manga.title)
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
    private var scrollingItself: some View {
        surface
            .onChange(of: scenePhase) { _, phase in
                guard phase != .active else { return }
                clock.rest()
                flushProgress()
                // The app saves the encrypted library at the same moment, maybe before this page was in it.
                Vault.shared.flushNow()
            }
            .onChange(of: autoScrolling && !overlay && !showingOptions && !showingChapters, initial: true) { _, runs in
                if runs, activeMode == .webtoon { strip.startScrolling() } else { strip.stopScrolling() }
            }
            .onChange(of: scrollSpeed, initial: true) { strip.speed = ScrollSpeed.points(scrollSpeed) }
            .task(id: AutoTurn(on: autoScrolling && !overlay && !showingOptions && !showingChapters && activeMode.isPaged && !loading,
                               page: current, speed: scrollSpeed)) { await turnAutomatically() }
    }

    private var screen: some View {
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
    private var surface: some View {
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

    private func webtoon(size: CGSize) -> some View {
        ScrollView(.vertical) {
            LazyVStack(spacing: 0) {
                ForEach(pages.indices, id: \.self) { index in
                    PageView(page: pages[index], index: index, headers: headers, zoomable: false, fit: false,
                             translating: pageTranslation)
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

                Button { showingChapters = true } label: {
                    VStack(spacing: 1) {
                        Text(session.manga.title).font(.subheadline.weight(.semibold)).lineLimit(1)
                        HStack(spacing: 4) {
                            if privately { Image(systemName: "eyeglasses").accessibilityLabel("Private Reading") }
                            Text(chapter.displayTitle).lineLimit(1)
                            Image(systemName: "chevron.down").font(.caption2.weight(.semibold))
                        }
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 8)
                    .frame(maxWidth: .infinity)
                    .contentShape(.capsule)
                    .glassEffect(.regular.interactive(), in: .capsule)
                }
                .buttonStyle(.plain)
                .accessibilityHint("Shows all chapters")

                Menu {
                    if translation != nil {
                        Button("Show Original", systemImage: "xmark") { stopTranslating() }
                    }
                    Picker("Translate From", selection: Binding(get: { translation == nil ? nil : language },
                                                                set: { if let choice = $0 { translate(from: choice) } })) {
                        ForEach(PageLanguage.allCases) { Text($0.label).tag(PageLanguage?.some($0)) }
                    }
                } label: {
                    Image(systemName: "translate").font(.body.weight(.semibold)).frame(width: 22, height: 22)
                        .foregroundStyle(translation != nil ? Color.accentColor : Color.primary)
                        .symbolEffect(.pulse, isActive: translation != nil && translator.working > 0)
                } primaryAction: {
                    if translation != nil { stopTranslating() } else if let language { translate(from: language) } else { choosingLanguage = true }
                }
                .buttonStyle(.glass)
                .buttonBorderShape(.circle)
                .controlSize(.large)
                .accessibilityLabel("Translate to English")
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
            Divider()
            Button(autoScrolling ? "Stop Auto-Scroll" : "Auto-Scroll", systemImage: autoScrolling ? "stop.fill" : "play.fill") {
                autoScrolling.toggle()
                if autoScrolling { overlay = false }
            }
            .disabled(pages.isEmpty)
            Toggle("Private Reading", systemImage: "eyeglasses", isOn: $privately)
            Button("Reader Options…", systemImage: "slider.horizontal.3") { showingOptions = true }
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
        VStack(spacing: 10) {
            if autoScrolling {
                AutoScrollBar { overlay = false } stop: { autoScrolling = false }
            }
            controls
        }
    }

    private var controls: some View {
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

    /// What was chosen for this title before, or what its source says.
    private func readTitleSettings() {
        let settings = TitleSettings.find(session.manga.key, in: context)
        mode = settings?.mode
        language = settings?.pageLanguage ?? PageLanguage.guess(
            chapter: chapter, source: manager.source(id: session.manga.sourceId)?.info.language, tags: session.manga.tags)
    }

    private func choose(_ new: ReadingMode?) {
        mode = new
        strip.reset()
        if !privately { TitleSettings.edit(session.manga, in: context) { $0.mode = new } }
    }

    private func translate(from new: PageLanguage) {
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

    private func stopTranslating() {
        translateAhead?.cancel()
        translator.titles[session.manga.key] = nil
        translator.stop()
        translation = nil
    }

    /// Translates the next pages while this one is being read.
    private func translatePages(from index: Int) {
        guard translation != nil, index < pages.count, let language else { return }
        translateAhead?.cancel()
        let upcoming = Array(pages[index...].prefix(ProcessInfo.processInfo.isLowPowerModeEnabled ? 1 : 3))
        let headers = headers, manga = session.manga, cropped = crops
        translateAhead = Task {
            await translator.translateAhead(upcoming, headers: headers, manga: manga, language: language, cropped: cropped)
        }
    }

    private func handleTap(at location: CGPoint, size: CGSize) {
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
    private func tapMiddle(twice: () -> Void) {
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

    private func turnAutomatically() async {
        guard autoScrolling, !overlay, !showingOptions, !showingChapters, activeMode.isPaged, !loading, !pages.isEmpty else { return }
        try? await Task.sleep(for: .seconds(ScrollSpeed.secondsPerPage(scrollSpeed)))
        guard !Task.isCancelled else { return }
        let next = (current ?? 0) + 1
        if next < pages.count {
            withAnimation(.smooth(duration: 0.35)) { current = next }
        } else {
            endOfStrip()
        }
    }

    /// Goes on to the next chapter, unless that is turned off or there is none.
    private func endOfStrip() {
        guard autoScrolling, !loading else { return }
        if pullsToNext { return finishAndGoOn() }
        saveProgress(pages.count - 1)
        autoScrolling = false
        overlay = true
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
        clock.rest()
        flushProgress()
        strip.reset()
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
    private func deleteFinished() {
        for id in finished { DownloadManager.shared.delete(id) }
        finished = []
    }

    private func prefetch(from index: Int) {
        guard index < pages.count else { return }
        let upcoming = Array(pages[index...].prefix(10))
        let headers = headers, cropped = crops
        Task { await ImageLoader.shared.prefetch(upcoming, headers: headers, cropped: cropped) }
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

    private func record(_ key: String) -> ChapterProgress? {
        try? context.fetch(FetchDescriptor<ChapterProgress>(predicate: #Predicate { $0.key == key })).first
    }

    /// A page is on screen. It is written down once it stays there for a moment, or when the chapter is left.
    private func turned(to index: Int) {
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

    private func flushProgress() {
        if let unsaved { saveProgress(unsaved) } else if !privately { clock.save(in: context) }
    }

    private func saveProgress(_ index: Int) {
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

/// The title and language of pages that are being translated.
struct PageTranslation: Equatable {
    var manga: Manga
    var language: PageLanguage
}

/// One page, loaded lazily. Paged mode pages can be pinch-zoomed.
struct PageView: View {
    let page: Page
    let index: Int
    let headers: [String: String]
    let zoomable: Bool
    let fit: Bool
    /// Without the empty margin around it.
    let cropped: Bool
    /// Set while pages are being translated.
    let translating: PageTranslation?

    @State private var image: UIImage?
    @State private var imageIsCropped: Bool
    @State private var bubbles: [TranslatedBubble] = []
    @State private var failed: String?

    init(page: Page, index: Int, headers: [String: String], zoomable: Bool, fit: Bool, cropped: Bool = false, translating: PageTranslation? = nil) {
        self.page = page
        self.index = index
        self.headers = headers
        self.zoomable = zoomable
        self.fit = fit
        self.cropped = cropped
        self.translating = translating
        // A page that was prefetched shows on the first frame, with no spinner.
        _image = State(initialValue: ImageLoader.shared.cachedImage(for: page, cropped: cropped))
        _imageIsCropped = State(initialValue: cropped)
        if let translating {
            _bubbles = State(initialValue: TranslationStore.peek(PageTranslator.key(page, language: translating.language, cropped: cropped)) ?? [])
        }
    }

    private struct LoadKey: Equatable {
        var page: Page
        var cropped: Bool
    }

    private struct TranslationKey: Equatable {
        var page: Page
        var language: PageLanguage?
        var picture: ObjectIdentifier?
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
        .task(id: LoadKey(page: page, cropped: cropped)) { await load() }
        .task(id: TranslationKey(page: page, language: translating?.language, picture: image.map(ObjectIdentifier.init))) { await translate() }
        .onAppear {
            guard image == nil else { return }
            image = ImageLoader.shared.cachedImage(for: page, cropped: cropped)
            imageIsCropped = cropped
        }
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
        let isCropped = imageIsCropped
        if TranslationStore.peek(PageTranslator.key(page, language: translating.language, cropped: isCropped)) == nil { bubbles = [] }
        guard let found = try? await PageTranslator.shared.bubbles(
            for: page, image: image, manga: translating.manga, language: translating.language, cropped: isCropped) else { return }
        if !Task.isCancelled { bubbles = found }
    }

    private func load() async {
        failed = nil
        if image != nil, imageIsCropped == cropped { return }
        do {
            let loaded = cropped ? try await ImageLoader.shared.croppedImage(for: page, headers: headers)
                : try await ImageLoader.shared.image(for: page, headers: headers)
            // Scrolled away in the meantime: it stays in the cache, not in the view.
            if !Task.isCancelled {
                image = loaded
                imageIsCropped = cropped
            }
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
        private static let all = NSHashTable<ZoomView>.weakObjects()

        /// Whether the page on screen is zoomed in.
        static var isZoomed: Bool { all.allObjects.contains { $0.window != nil && $0.zoomScale > 1.01 } }

        override init(frame: CGRect) {
            super.init(frame: frame)
            Self.all.add(self)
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
                // The sides turn pages.
                let side = gesture.location(in: nil).x / max(window?.bounds.width ?? 1, 1)
                guard (1.0 / 3...2.0 / 3).contains(side) else { return }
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
