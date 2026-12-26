import SwiftUI
import UIKit

/// The translated bubbles over a webtoon page.
struct BubbleOverlay: UIViewRepresentable {
    let bubbles: [TranslatedBubble]
    let imageSize: CGSize

    func makeUIView(context: Context) -> BubbleLayer { BubbleLayer() }
    func updateUIView(_ view: BubbleLayer, context: Context) { view.display(bubbles, imageSize: imageSize) }
}

/// Draws translations over the original text of a page.
///
/// It takes no touches itself. The reader asks it about every tap first, so a tap on a bubble never also turns the
/// page, and this works the same in a zoomed page and in a webtoon.
final class BubbleLayer: UIView {
    private static let all = NSHashTable<BubbleLayer>.weakObjects()

    private var bubbles: [TranslatedBubble] = []
    private var imageSize = CGSize.zero
    private var labels: [UILabel] = []
    private var laidOut = CGSize.zero

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        backgroundColor = .clear
        Self.all.add(self)
    }

    required init?(coder: NSCoder) { fatalError() }

    /// Shows the original text of the bubble at a point in the window, or its translation again. False if none is there.
    static func toggleBubble(at point: CGPoint) -> Bool {
        for layer in all.allObjects where layer.window != nil && !layer.isHidden {
            let place = layer.convert(point, from: nil)
            guard layer.bounds.contains(place), let label = layer.labels.last(where: { $0.frame.contains(place) }) else { continue }
            UIView.animate(withDuration: 0.15) { label.alpha = label.alpha == 0 ? 1 : 0 }
            return true
        }
        return false
    }

    func display(_ new: [TranslatedBubble], imageSize size: CGSize) {
        guard new != bubbles || size != imageSize else { return }
        bubbles = new
        imageSize = size
        labels.forEach { $0.removeFromSuperview() }
        labels = new.map { bubble in
            let label = UILabel()
            label.text = bubble.text
            label.numberOfLines = 0
            label.textAlignment = .center
            label.textColor = bubble.isDark ? .white : .black
            let c = bubble.background.count == 3 ? bubble.background : [1, 1, 1]
            label.backgroundColor = UIColor(red: c[0], green: c[1], blue: c[2], alpha: 1)
            label.clipsToBounds = true
            // Sharp when the page is zoomed in, too.
            label.contentScaleFactor = max(traitCollection.displayScale, 2) * 2
            label.accessibilityHint = "Translated"
            addSubview(label)
            return label
        }
        laidOut = .zero
        setNeedsLayout()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard bounds.size != laidOut, imageSize.width > 0, imageSize.height > 0, bounds.width > 0 else { return }
        laidOut = bounds.size
        let scale = min(bounds.width / imageSize.width, bounds.height / imageSize.height)
        let picture = CGRect(
            x: (bounds.width - imageSize.width * scale) / 2, y: (bounds.height - imageSize.height * scale) / 2,
            width: imageSize.width * scale, height: imageSize.height * scale)
        for (bubble, label) in zip(bubbles, labels) {
            let box = CGRect(
                x: picture.minX + bubble.box.minX * picture.width, y: picture.minY + bubble.box.minY * picture.height,
                width: bubble.box.width * picture.width, height: bubble.box.height * picture.height)
            let largest = min(max(bubble.lineHeight * picture.width * 0.9, 9), 28)
            let (frame, size) = Self.fit(bubble.text, in: Self.widened(box, inside: picture), inside: picture, largest: largest)
            label.frame = frame
            label.font = Self.font(size)
            label.layer.cornerRadius = min(8, frame.height / 4)
        }
    }

    /// A column of Japanese or Chinese is too narrow for English words, but the bubble around it is wider than the text.
    static func widened(_ box: CGRect, inside page: CGRect) -> CGRect {
        guard box.height > box.width * 1.6 else { return box }
        let width = min(box.height / 1.6, box.width * 2.2)
        let wide = CGRect(x: box.midX - width / 2, y: box.minY, width: width, height: box.height).intersection(page)
        return wide.isNull ? box : wide
    }

    static func font(_ size: CGFloat) -> UIFont { .systemFont(ofSize: size, weight: .semibold) }

    /// The largest type that fits. English often needs more room than Korean, so a box that would only take
    /// tiny type grows a little.
    static func fit(_ text: String, in box: CGRect, inside page: CGRect, largest: CGFloat) -> (frame: CGRect, size: CGFloat) {
        let readable: CGFloat = 9.5
        var result = (frame: box, size: CGFloat(5))
        for growth in [1, 1.25, 1.5] as [CGFloat] {
            let frame = box.insetBy(dx: -box.width * (growth - 1) / 2, dy: -box.height * (growth - 1) / 2).intersection(page)
            guard !frame.isNull else { break }
            result = (frame, fontSize(text, in: frame.insetBy(dx: 2, dy: 1).size, largest: largest))
            if result.size >= min(readable, largest) { break }
        }
        return result
    }

    private static func fontSize(_ text: String, in space: CGSize, largest: CGFloat) -> CGFloat {
        let words = text.split(whereSeparator: \.isWhitespace).map(String.init)
        func fits(_ size: CGFloat) -> Bool {
            let attributes: [NSAttributedString.Key: Any] = [.font: font(size)]
            // A word that is too wide would be broken in the middle.
            guard words.allSatisfy({ ($0 as NSString).size(withAttributes: attributes).width <= space.width }) else { return false }
            let needed = (text as NSString).boundingRect(
                with: CGSize(width: space.width, height: .greatestFiniteMagnitude),
                options: [.usesLineFragmentOrigin, .usesFontLeading], attributes: attributes, context: nil)
            return needed.height <= space.height
        }
        var low: CGFloat = 5, high = max(largest, 5)
        if fits(high) { return high }
        while high - low > 0.5 {
            let middle = (low + high) / 2
            if fits(middle) { low = middle } else { high = middle }
        }
        return low
    }
}
