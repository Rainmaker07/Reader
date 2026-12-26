import SwiftUI
import UIKit

/// A cover on the whole screen, in the best size its site has.
struct CoverViewer: View {
    let url: URL
    let sourceId: String
    @Environment(\.dismiss) private var dismiss
    @State private var image: UIImage?
    @State private var loading = true

    init(url: URL, sourceId: String) {
        self.url = url
        self.sourceId = sourceId
        // The one just tapped is there at once; the large one replaces it.
        _image = State(initialValue: ThumbnailCache.peek(url, size: CoverSettings.shared.quality.dimension))
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            if let image {
                ZoomableImage(image: image).ignoresSafeArea()
            } else if !loading {
                ContentUnavailableView("Couldn't Load Cover", systemImage: "photo")
            }
            if loading { ProgressView().tint(.white) }
        }
        .overlay(alignment: .topTrailing) {
            Button {
                dismiss()
            } label: {
                Image(systemName: "xmark").font(.body.weight(.semibold)).frame(width: 22, height: 22)
            }
            .buttonStyle(.glass)
            .buttonBorderShape(.circle)
            .accessibilityLabel("Close")
            .padding()
        }
        .preferredColorScheme(.dark)
        .task { await load() }
    }

    private func load() async {
        let source = url.isFileURL ? nil : await SourceManager.shared.loadedSource(id: sourceId)
        let best = try? await CoverAddress.load(url, preferring: .original) { address in
            let headers = await source?.imageHeaders(for: address) ?? [:]
            return try await ImageLoader.shared.image(for: address.isFileURL ? .file(address) : .remote(address, headers: [:]), headers: headers)
        }
        guard !Task.isCancelled else { return }
        if let best { image = best }
        loading = false
    }
}
