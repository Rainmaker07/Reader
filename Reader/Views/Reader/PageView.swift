import SwiftUI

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
    /// Told whether the page is still waiting for its picture.
    var loading: (Bool) -> Void = { _ in }

    @State private var image: UIImage?
    @State private var imageIsCropped: Bool
    @State private var bubbles: [TranslatedBubble] = []
    @State private var failed: String?

    init(page: Page, index: Int, headers: [String: String], zoomable: Bool, fit: Bool, cropped: Bool = false, translating: PageTranslation? = nil,
         loading: @escaping (Bool) -> Void = { _ in }) {
        self.page = page
        self.index = index
        self.headers = headers
        self.zoomable = zoomable
        self.fit = fit
        self.cropped = cropped
        self.translating = translating
        self.loading = loading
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
        .onChange(of: image == nil && failed == nil, initial: true) { _, waiting in loading(waiting) }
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
