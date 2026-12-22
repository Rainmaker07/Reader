import SwiftUI

/// Async image that understands every page origin and attaches per-source headers.
struct RemoteImage: View {
    let url: URL?
    var sourceId: String?
    var maxDimension: CGFloat = 600
    var contentMode: ContentMode = .fill
    /// Set for a library title: its cover is kept on the device and only compared with the site now and then.
    var saved: Manga?

    @State private var image: UIImage?
    /// What `image` shows, so coming back on screen doesn't load it again and a new address replaces it.
    @State private var shownURL: URL?
    @State private var failed = false

    init(url: URL?, sourceId: String? = nil, maxDimension: CGFloat = 600, contentMode: ContentMode = .fill,
         saved: Manga? = nil) {
        self.url = url
        self.sourceId = sourceId
        self.maxDimension = maxDimension
        self.contentMode = contentMode
        self.saved = saved
        // Covers seen before show on the very first frame instead of flashing a placeholder.
        var known = ThumbnailCache.peek(url, size: maxDimension)
        var knownURL = known == nil ? nil : url
        // A library cover is read from the device right here, so it is part of the first frame too.
        if known == nil, let saved, let record = CoverStore.load(saved.key),
           let picture = try? ImageLoader.decode(record.image, maxDimension: maxDimension) {
            known = picture
            knownURL = URL(string: record.url)
            if let url, knownURL == url { ThumbnailCache.store(picture, for: url, size: maxDimension) }
        }
        _image = State(initialValue: known)
        _shownURL = State(initialValue: knownURL)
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
        if let saved { return await keep(saved) }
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

    /// Shows the kept cover, and once per launch looks whether the site has a different one.
    private func keep(_ manga: Manga) async {
        guard let url else {
            if image == nil { failed = true }
            return
        }
        if shownURL != url, let cached = ThumbnailCache.peek(url, size: maxDimension) { show(cached, for: url) }
        let mark = "\(manga.key)|\(url.absoluteString)"
        let old = CoverStore.load(manga.key)
        if image != nil, shownURL == url, old != nil, CoverStore.checked.contains(mark) { return }
        failed = false
        CoverStore.checked.insert(mark)
        do {
            let data = try await download(url)
            let digest = CoverStore.digest(data)
            if image != nil, shownURL == url, old?.digest == digest, old?.url == url.absoluteString { return }
            let size = maxDimension
            let (picture, copy) = try await Task.detached(priority: .utility) {
                let picture = try ImageLoader.decode(data, maxDimension: size)
                return (picture, picture.jpegData(compressionQuality: 0.85))
            }.value
            if let copy {
                // Throws when the key for this title isn't loaded: then nothing is written.
                do {
                    let sealing = try Vault.shared.sealing(for: manga)
                    CoverStore.save(.init(url: url.absoluteString, digest: digest, image: copy), for: manga.key, sealing: sealing)
                } catch {}
            }
            ThumbnailCache.store(picture, for: url, size: size)
            show(picture, for: url)
        } catch {
            // The kept cover stays; try again next time.
            CoverStore.checked.remove(mark)
            if image == nil, !Task.isCancelled { failed = true }
        }
    }

    /// The cover as the site has it now, not as an earlier answer was cached.
    private func download(_ url: URL) async throws -> Data {
        if url.isFileURL { return try FileVault.read(url) }
        var request = URLRequest(url: url)
        request.cachePolicy = .reloadIgnoringLocalCacheData
        if let sourceId, let source = await SourceManager.shared.loadedSource(id: sourceId) {
            await source.imageHeaders(for: url).forEach { request.setValue($1, forHTTPHeaderField: $0) }
        }
        let response = try await HTTP.send(request, image: true)
        guard (200..<400).contains(response.status) else { throw SourceError("Image HTTP \(response.status)") }
        return response.data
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
