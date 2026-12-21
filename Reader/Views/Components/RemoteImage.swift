import SwiftUI

/// Async image that understands every page origin and attaches per-source headers.
struct RemoteImage: View {
    let url: URL?
    var sourceId: String?
    var maxDimension: CGFloat = 600
    var contentMode: ContentMode = .fill

    @State private var image: UIImage?
    /// What `image` shows, so coming back on screen doesn't load it again and a new address replaces it.
    @State private var shownURL: URL?
    @State private var failed = false

    init(url: URL?, sourceId: String? = nil, maxDimension: CGFloat = 600, contentMode: ContentMode = .fill) {
        self.url = url
        self.sourceId = sourceId
        self.maxDimension = maxDimension
        self.contentMode = contentMode
        // Covers seen before show on the very first frame instead of flashing a placeholder.
        let known = ThumbnailCache.peek(url, size: maxDimension)
        _image = State(initialValue: known)
        _shownURL = State(initialValue: known == nil ? nil : url)
    }

    var body: some View {
        ZStack {
            if let image {
                Image(uiImage: image)
                    .resizable()
                    .aspectRatio(contentMode: contentMode)
                    .transition(.opacity)
            } else {
                Rectangle()
                    .fill(.fill.tertiary)
                    .overlay {
                        if failed {
                            Image(systemName: "photo")
                                .font(.title2)
                                .foregroundStyle(.tertiary)
                        }
                    }
            }
        }
        .animation(.easeOut(duration: 0.2), value: image != nil)
        .task(id: url) { await load() }
    }

    private func load() async {
        guard let url else {
            image = nil
            shownURL = nil
            failed = true
            return
        }
        failed = false
        if image != nil, shownURL == url { return }
        if let cached = ThumbnailCache.peek(url, size: maxDimension) {
            show(cached, for: url)
            return
        }
        image = nil
        let page: Page = url.isFileURL ? .file(url) : .remote(url, headers: [:])
        guard !url.isFileURL, let sourceId else {
            do { try await fetch(page, for: url) } catch { if !Task.isCancelled { failed = true } }
            return
        }
        do {
            let source = SourceManager.shared.source(id: sourceId)
            try await fetch(page, for: url, headers: await source?.imageHeaders(for: url) ?? [:])
        } catch {
            // Right after launch the extension may not have started yet; some covers need the headers it knows.
            guard !Task.isCancelled else { return }
            let waited = !SourceManager.shared.isReady
            if waited, let source = await SourceManager.shared.loadedSource(id: sourceId),
               (try? await fetch(page, for: url, headers: await source.imageHeaders(for: url))) != nil { return }
            if !Task.isCancelled { failed = true }
        }
    }

    private func fetch(_ page: Page, for url: URL, headers: [String: String] = [:]) async throws {
        let loaded = try await ImageLoader.shared.image(for: page, headers: headers, maxDimension: maxDimension)
        ThumbnailCache.store(loaded, for: url, size: maxDimension)
        if !Task.isCancelled { show(loaded, for: url) }
    }

    private func show(_ picture: UIImage, for url: URL) {
        image = picture
        shownURL = url
    }
}
