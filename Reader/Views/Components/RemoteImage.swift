import SwiftUI

/// Async image that understands every page origin and attaches per-source headers.
struct RemoteImage: View {
    let url: URL?
    var sourceId: String?
    var maxDimension: CGFloat = 600
    var contentMode: ContentMode = .fill

    @State private var image: UIImage?
    @State private var failed = false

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
        guard let url else { failed = true; return }
        failed = false
        let page: Page = url.isFileURL ? .file(url) : .remote(url, headers: [:])
        var headers: [String: String] = [:]
        if !url.isFileURL, let sourceId, let source = await SourceManager.shared.source(id: sourceId) {
            headers = await source.imageHeaders(for: url)
        }
        do {
            image = try await ImageLoader.shared.image(for: page, headers: headers, maxDimension: maxDimension)
        } catch {
            failed = true
        }
    }
}
