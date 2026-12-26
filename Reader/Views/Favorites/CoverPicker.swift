import SwiftUI
import UIKit

/// Picks a part of one of a favorite chapter's pages as its cover: first roughly from tiles, then exactly.
struct CoverPicker: View {
    let favorite: FavoriteChapter
    @Environment(\.dismiss) private var dismiss
    @Environment(SourceManager.self) private var manager
    @State private var pages: [Page]
    @State private var headers: [String: String]
    @State private var path: [Spot]
    /// How many tiles each page takes, known once it is loaded. A webtoon's pages are long strips with many panels.
    @State private var parts: [Int: Int] = [:]
    @State private var error: String?

    struct Spot: Hashable {
        var page: Int
        var part = 0
    }

    private var spots: [Spot] {
        pages.indices.flatMap { page in (0..<parts[page, default: 1]).map { Spot(page: page, part: $0) } }
    }

    /// The reader hands over the pages it has open and starts with the one being read.
    init(favorite: FavoriteChapter, pages: [Page] = [], headers: [String: String] = [:], start: Int? = nil) {
        self.favorite = favorite
        _pages = State(initialValue: pages)
        _headers = State(initialValue: headers)
        _path = State(initialValue: start.map { [Spot(page: $0)] } ?? [])
    }

    private let columns = [GridItem(.adaptive(minimum: 100, maximum: 160), spacing: 10)]

    var body: some View {
        NavigationStack(path: $path) {
            ScrollView {
                if let error {
                    ContentUnavailableView {
                        Label("Couldn't Load Chapter", systemImage: "exclamationmark.triangle")
                    } description: {
                        Text(error)
                    } actions: {
                        Button("Try Again") { Task { await load() } }.buttonStyle(.glass)
                    }
                    .padding(.top, 60)
                } else if pages.isEmpty {
                    ProgressView().padding(60)
                } else {
                    LazyVGrid(columns: columns, spacing: 10) {
                        ForEach(spots, id: \.self) { spot in
                            NavigationLink(value: spot) {
                                PageTile(page: pages[spot.page], spot: spot, headers: headers) { count in
                                    if parts[spot.page] != count { parts[spot.page] = count }
                                }
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding()
                }
            }
            .navigationTitle("Choose a Panel")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                if favorite.coverData != nil {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button("Use Manga Cover") {
                            favorite.coverData = nil
                            dismiss()
                        }
                    }
                }
            }
            .navigationDestination(for: Spot.self) { spot in
                if pages.indices.contains(spot.page) {
                    CoverCropView(pages: pages, headers: headers, start: spot) { data in
                        favorite.coverData = data
                        dismiss()
                    }
                }
            }
        }
        // Dragging the picture must not drag the sheet away.
        .interactiveDismissDisabled()
        .task { if pages.isEmpty { await load() } }
    }

    private func load() async {
        error = nil
        guard let manga = favorite.manga, let chapter = favorite.chapter else {
            error = "This chapter can't be opened any more."
            return
        }
        do {
            let loaded = try await ChapterPages.load(manga: manga, chapter: chapter, manager: manager)
            headers = loaded.headers
            parts = [:]
            pages = loaded.pages
            if pages.isEmpty { error = "This chapter has no pages." }
        } catch {
            if !Task.isCancelled { self.error = error.localizedDescription }
        }
    }
}

/// One cover-shaped part of a page.
private struct PageTile: View {
    let page: Page
    let spot: CoverPicker.Spot
    let headers: [String: String]
    /// Told how many tiles the page takes.
    let found: (Int) -> Void
    @State private var image: UIImage?
    @State private var failed = false

    var body: some View {
        Color.secondary.opacity(0.15)
            .aspectRatio(2.0 / 3.0, contentMode: .fit)
            .overlay {
                if let image {
                    Image(uiImage: image).resizable().aspectRatio(contentMode: .fill)
                } else if failed {
                    Image(systemName: "exclamationmark.triangle").foregroundStyle(.secondary)
                } else {
                    ProgressView()
                }
            }
            .overlay(alignment: .bottomTrailing) {
                Text("\(spot.page + 1)").font(.caption2.weight(.bold).monospacedDigit()).foregroundStyle(.white)
                    .padding(.horizontal, 7).padding(.vertical, 3)
                    .background(.black.opacity(0.6), in: .capsule)
                    .padding(6)
            }
            .clipShape(.rect(cornerRadius: 10, style: .continuous))
            .contentShape(.rect(cornerRadius: 10))
            .task(id: page) { await load() }
            // The strip it is cut from is only kept in memory while it is on screen.
            .onDisappear { image = nil }
    }

    private func load() async {
        if image != nil { return }
        failed = false
        // Once more after a moment: many tiles at a time can be too much for a site.
        for attempt in 0..<2 {
            if attempt > 0 { try? await Task.sleep(for: .seconds(1)) }
            if Task.isCancelled { return }
            if let strip = try? await ImageLoader.shared.strip(for: page, headers: headers) {
                if Task.isCancelled { return }
                image = CoverCrop.tile(of: strip, part: spot.part)
                found(CoverCrop.parts(of: strip.size))
                return
            }
        }
        if !Task.isCancelled { failed = true }
    }
}

/// Move and zoom a page until the wanted part fills the frame.
private struct CoverCropView: View {
    let pages: [Page]
    let headers: [String: String]
    let save: (Data) -> Void
    @State private var spot: CoverPicker.Spot
    @State private var image: UIImage?
    @State private var failed: String?
    @State private var frame = CropFrame()

    init(pages: [Page], headers: [String: String], start: CoverPicker.Spot, save: @escaping (Data) -> Void) {
        self.pages = pages
        self.headers = headers
        self.save = save
        _spot = State(initialValue: start)
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            if let image {
                CropArea(image: image, part: spot.part, frame: frame).id(spot.page).ignoresSafeArea(edges: .bottom)
            } else if let failed {
                VStack(spacing: 12) {
                    Text(failed).font(.footnote).foregroundStyle(.white).multilineTextAlignment(.center)
                    Button("Try Again") { Task { await load() } }.buttonStyle(.glass)
                }
                .padding()
            } else {
                ProgressView().tint(.white)
            }
        }
        .overlay(alignment: .bottom) { pageBar }
        .navigationTitle("Choose Cover")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("Save") {
                    if let image, let rect = frame.selection?(), let data = CoverCrop.cover(from: image, rect: rect) { save(data) }
                }
                .disabled(image == nil)
            }
        }
        .task(id: spot.page) { await load() }
    }

    /// Steps through the whole chapter without going back to the grid: down a long page first, then to the next one.
    private var pageBar: some View {
        VStack(spacing: 10) {
            Text("Drag and pinch until the part you want fills the frame")
                .font(.footnote).foregroundStyle(.white).multilineTextAlignment(.center)
                .padding(.horizontal, 16).padding(.vertical, 8)
                .background(.black.opacity(0.6), in: .capsule)
                .allowsHitTesting(false)
            HStack(spacing: 14) {
                Button("Back", systemImage: "chevron.up") { step(-1) }
                Text("Page \(spot.page + 1) of \(pages.count)").font(.footnote.monospacedDigit()).foregroundStyle(.white)
                Button("Forward", systemImage: "chevron.down") { step(1) }
            }
            .labelStyle(.iconOnly)
            .buttonStyle(.glass)
        }
        .padding(.bottom, 12)
    }

    private func step(_ direction: Int) {
        if image != nil, frame.step?(direction) == true { return }
        guard pages.indices.contains(spot.page + direction) else { return }
        // Going back arrives at the end of the page before.
        spot = .init(page: spot.page + direction, part: direction > 0 ? 0 : .max)
    }

    private func load() async {
        image = nil
        failed = nil
        do {
            let loaded = try await ImageLoader.shared.image(for: pages[spot.page], headers: headers)
            if !Task.isCancelled { image = loaded }
        } catch {
            if !Task.isCancelled { failed = error.localizedDescription }
        }
    }
}

enum CoverCrop {
    static let size = CGSize(width: 480, height: 720)

    /// How many cover-shaped parts, one below the other, it takes to show a whole picture.
    static func parts(of size: CGSize) -> Int {
        guard size.width > 0 else { return 1 }
        // A sliver left at the end isn't worth its own tile: it can still be reached while framing.
        return max(1, Int((size.height / (size.width * 1.5) - 0.1).rounded(.up)))
    }

    static func tile(of strip: UIImage, part: Int) -> UIImage {
        guard let whole = strip.cgImage else { return strip }
        let width = CGFloat(whole.width), height = (width * 1.5).rounded()
        guard CGFloat(whole.height) > height else { return strip }
        // The last one ends where the picture does.
        let top = min(CGFloat(part) * height, CGFloat(whole.height) - height)
        return whole.cropping(to: CGRect(x: 0, y: top, width: width, height: height)).map { UIImage(cgImage: $0) } ?? strip
    }

    /// Cuts a part (in the picture's points) out as a small cover.
    static func cover(from image: UIImage, rect: CGRect) -> Data? {
        guard rect.width > 0, rect.height > 0, image.size.width > 0 else { return nil }
        let scale = size.width / rect.width
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        return UIGraphicsImageRenderer(size: size, format: format).jpegData(withCompressionQuality: 0.8) { _ in
            image.draw(in: CGRect(x: -rect.minX * scale, y: -rect.minY * scale,
                                  width: image.size.width * scale, height: image.size.height * scale))
        }
    }
}

/// Lets the buttons talk to the view below.
private final class CropFrame {
    var selection: (() -> CGRect)?
    /// Moves up or down by one frame. False when it is at the end already.
    var step: ((Int) -> Bool)?
}

private struct CropArea: UIViewRepresentable {
    let image: UIImage
    /// Where to start.
    let part: Int
    let frame: CropFrame

    func makeUIView(context: Context) -> CropView {
        let view = CropView(image: image, part: part)
        frame.selection = { [weak view] in view?.selection ?? .zero }
        frame.step = { [weak view] in view?.step($0) ?? false }
        return view
    }

    func updateUIView(_ view: CropView, context: Context) {}
}

/// A picture that can be moved and zoomed behind a fixed cover-shaped frame, which it always fills.
private final class CropView: UIView, UIScrollViewDelegate {
    private let scroll = UIScrollView()
    private let picture: UIImageView
    private let shade = CAShapeLayer()
    private let border = CAShapeLayer()
    private var laidOut = CGSize.zero
    private var opening = CGRect.zero
    private let part: Int

    init(image: UIImage, part: Int) {
        self.part = part
        picture = UIImageView(image: image)
        super.init(frame: .zero)
        clipsToBounds = true
        scroll.delegate = self
        scroll.contentInsetAdjustmentBehavior = .never
        scroll.showsVerticalScrollIndicator = false
        scroll.showsHorizontalScrollIndicator = false
        scroll.alwaysBounceVertical = true
        scroll.alwaysBounceHorizontal = true
        scroll.addSubview(picture)
        addSubview(scroll)
        shade.fillRule = .evenOdd
        shade.fillColor = UIColor.black.withAlphaComponent(0.6).cgColor
        border.fillColor = nil
        border.strokeColor = UIColor.white.cgColor
        border.lineWidth = 2
        layer.addSublayer(shade)
        layer.addSublayer(border)
    }

    required init?(coder: NSCoder) { fatalError() }

    override func layoutSubviews() {
        super.layoutSubviews()
        let image = picture.image?.size ?? .zero
        guard bounds.size != laidOut, bounds.width > 80, bounds.height > 160, image.width > 0, image.height > 0 else { return }
        laidOut = bounds.size
        let width = min(bounds.width - 72, (bounds.height - 120) * 2 / 3)
        opening = CGRect(x: (bounds.width - width) / 2, y: (bounds.height - width * 1.5) / 2 - 10, width: width, height: width * 1.5)

        scroll.frame = bounds
        scroll.minimumZoomScale = 0.01
        scroll.zoomScale = 1
        picture.frame = CGRect(origin: .zero, size: image)
        scroll.contentSize = image
        // With these insets the picture can reach every edge of the frame, but never leave a gap in it.
        scroll.contentInset = UIEdgeInsets(top: opening.minY, left: opening.minX,
                                           bottom: bounds.height - opening.maxY, right: bounds.width - opening.maxX)
        let fill = max(opening.width / image.width, opening.height / image.height)
        scroll.minimumZoomScale = fill
        scroll.maximumZoomScale = fill * 8
        scroll.zoomScale = fill
        scroll.contentOffset = CGPoint(x: (image.width * fill - opening.width) / 2 - opening.minX,
                                       y: min(CGFloat(part) * opening.height, image.height * fill - opening.height) - opening.minY)

        let hole = UIBezierPath(roundedRect: opening, cornerRadius: 14)
        let path = UIBezierPath(rect: bounds)
        path.append(hole)
        shade.path = path.cgPath
        border.path = hole.cgPath
    }

    func viewForZooming(in scrollView: UIScrollView) -> UIView? { picture }

    func step(_ direction: Int) -> Bool {
        let top = -opening.minY, bottom = max(top, scroll.contentSize.height - opening.maxY)
        let now = scroll.contentOffset.y
        guard direction > 0 ? now < bottom - 1 : now > top + 1 else { return false }
        let next = min(max(now + CGFloat(direction) * opening.height, top), bottom)
        scroll.setContentOffset(CGPoint(x: scroll.contentOffset.x, y: next), animated: true)
        return true
    }

    /// The part of the picture inside the frame.
    var selection: CGRect {
        let image = picture.image?.size ?? .zero
        let zoom = scroll.zoomScale
        guard zoom > 0 else { return .zero }
        let width = min(opening.width / zoom, image.width), height = min(opening.height / zoom, image.height)
        // Kept inside the picture, even when saved in the middle of a bounce.
        let x = min(max((scroll.contentOffset.x + opening.minX) / zoom, 0), image.width - width)
        let y = min(max((scroll.contentOffset.y + opening.minY) / zoom, 0), image.height - height)
        return CGRect(x: x, y: y, width: width, height: height)
    }
}

/// Decoded covers of favorite chapters.
@MainActor
enum FavoriteCovers {
    private static let cache: NSCache<NSString, UIImage> = {
        let c = NSCache<NSString, UIImage>()
        c.totalCostLimit = 48 << 20
        return c
    }()

    static func picture(for favorite: FavoriteChapter) -> UIImage? {
        guard let data = favorite.coverData else { return nil }
        let key = "\(favorite.key)|\(data.count)|\(data.sampledHash)" as NSString
        if let known = cache.object(forKey: key) { return known }
        guard let picture = try? ImageLoader.decode(data, maxDimension: CoverCrop.size.height) else { return nil }
        cache.setObject(picture, forKey: key, cost: Int(picture.size.width * picture.size.height * 4))
        return picture
    }

    static func forget() { cache.removeAllObjects() }
}
