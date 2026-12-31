import SwiftUI
import UIKit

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
