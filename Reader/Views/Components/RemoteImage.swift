import SwiftUI

/// Async image that understands every page origin and attaches per-source headers.
struct RemoteImage: View {
    let url: URL?
    var sourceId: String?
    /// A fixed size. Without one it follows the Cover Quality setting.
    private let fixed: CGFloat?
    var contentMode: ContentMode = .fill
    /// Set for a library title: its cover is kept on the device and only compared with the site now and then.
    var saved: Manga?

    @State private var image: UIImage?
    /// What `image` shows, so coming back on screen doesn't load it again and a new address replaces it.
    @State private var shownURL: URL?
    @State private var shownSize: CGFloat
    @State private var failed = false

    init(url: URL?, sourceId: String? = nil, maxDimension: CGFloat? = nil, contentMode: ContentMode = .fill,
         saved: Manga? = nil) {
        self.url = url
        self.sourceId = sourceId
        fixed = maxDimension
        self.contentMode = contentMode
        self.saved = saved
        // Covers seen before show on the very first frame instead of flashing a placeholder.
        let size = maxDimension ?? CoverSettings.shared.quality.dimension
        var known = ThumbnailCache.peek(url, size: size)
        var knownURL = known == nil ? nil : url
        var knownSize = size
        // A library cover is read from the device right here, so it is part of the first frame too.
        if known == nil, let saved, let kept = CoverStore.picture(for: saved.key, maxDimension: size) {
            known = kept.picture
            knownURL = kept.url
            knownSize = kept.size
        }
        _image = State(initialValue: known)
        _shownURL = State(initialValue: knownURL)
        _shownSize = State(initialValue: knownSize)
    }

    private struct Wanted: Equatable {
        var url: URL?
        var size: CGFloat
    }

    private var maxDimension: CGFloat { fixed ?? CoverSettings.shared.quality.dimension }

    /// Which of a site's sizes to ask for.
    private var variant: CoverAddress.Size? {
        switch CoverSettings.shared.quality {
        case .saver: fixed == nil ? .small : nil
        case .standard: nil
        case .high: maxDimension >= 600 ? .large : nil
        }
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
        .task(id: Wanted(url: url, size: maxDimension)) { await load() }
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
        let size = maxDimension
        if image != nil, shownURL == url, shownSize == size { return }
        if let cached = ThumbnailCache.peek(url, size: size) {
            show(cached, for: url, size: size)
            return
        }
        // The same cover in another size stays until the new one is in.
        if shownURL != url { image = nil }
        guard !url.isFileURL, let sourceId else {
            do { try await fetch(url, source: nil) } catch { if !Task.isCancelled { failed = true } }
            return
        }
        do {
            try await fetch(url, source: SourceManager.shared.source(id: sourceId))
        } catch {
            // Right after launch the extension may not have started yet; some covers need the headers it knows.
            guard !Task.isCancelled else { return }
            let waited = !SourceManager.shared.isReady
            if waited, let source = await SourceManager.shared.loadedSource(id: sourceId),
               (try? await fetch(url, source: source)) != nil { return }
            if !Task.isCancelled { failed = true }
        }
    }

    /// Shows the kept cover, and once per launch looks whether the site has a different one.
    private func keep(_ manga: Manga) async {
        guard let url else {
            if image == nil { failed = true }
            return
        }
        let size = maxDimension, key = manga.key
        if shownURL != url || shownSize != size, let cached = ThumbnailCache.peek(url, size: size) { show(cached, for: url, size: size) }
        let mark = "\(key)|\(Int(size))|\(url.absoluteString)"
        let current = image != nil && shownURL == url && shownSize == size
        if current, CoverStore.checked.contains(mark) { return }
        failed = false
        CoverStore.checked.insert(mark)
        do {
            let data = try await CoverAddress.load(url, preferring: variant) { try await download($0) }
            let fresh = try await Task.detached(priority: .utility) { () -> (picture: UIImage, record: CoverStore.Record?)? in
                let digest = CoverStore.digest(data)
                if current, let old = CoverStore.load(key), old.digest == digest, old.url == url.absoluteString, old.pixels == size { return nil }
                let picture = try ImageLoader.decode(data, maxDimension: size)
                let copy = picture.jpegData(compressionQuality: 0.85)
                return (picture, copy.map { CoverStore.Record(url: url.absoluteString, digest: digest, image: $0, size: size) })
            }.value
            guard let fresh else { return }
            // The mark is gone when the title left the library in the meantime: then its cover isn't kept.
            if let record = fresh.record, CoverStore.checked.contains(mark) {
                // Throws when the key for this title isn't loaded: then nothing is written.
                do {
                    let sealing = try Vault.shared.sealing(for: manga)
                    CoverStore.save(record, for: key, sealing: sealing)
                } catch {}
            }
            ThumbnailCache.store(fresh.picture, for: url, size: size)
            if !Task.isCancelled { show(fresh.picture, for: url, size: size) }
        } catch {
            // The kept cover stays; try again next time.
            CoverStore.checked.remove(mark)
            if image == nil, !Task.isCancelled { failed = true }
        }
    }

    /// The cover as the site has it now. An unchanged one costs a short "not modified" answer, not a download.
    private func download(_ url: URL) async throws -> Data {
        if url.isFileURL { return try await Task.detached(priority: .utility) { try FileVault.read(url) }.value }
        var request = URLRequest(url: url)
        request.cachePolicy = .reloadRevalidatingCacheData
        if let sourceId, let source = await SourceManager.shared.loadedSource(id: sourceId) {
            await source.imageHeaders(for: url).forEach { request.setValue($1, forHTTPHeaderField: $0) }
        }
        let response = try await HTTP.send(request, image: true)
        guard (200..<400).contains(response.status) else { throw SourceError("Image HTTP \(response.status)") }
        // A site may answer with a page instead of an error.
        guard UIImage(data: response.data) != nil else { throw SourceError("Unreadable image") }
        return response.data
    }

    private func fetch(_ url: URL, source: (any MangaSource)?) async throws {
        let size = maxDimension
        let loaded = try await CoverAddress.load(url, preferring: variant) { address in
            let headers = await source?.imageHeaders(for: address) ?? [:]
            let page: Page = address.isFileURL ? .file(address) : .remote(address, headers: [:])
            return try await ImageLoader.shared.image(for: page, headers: headers, maxDimension: size)
        }
        ThumbnailCache.store(loaded, for: url, size: size)
        if !Task.isCancelled { show(loaded, for: url, size: size) }
    }

    private func show(_ picture: UIImage, for url: URL, size: CGFloat) {
        image = picture
        shownURL = url
        shownSize = size
    }
}
