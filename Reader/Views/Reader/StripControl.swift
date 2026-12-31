import SwiftUI
import UIKit

/// Zoom, tap scrolling and automatic scrolling of a webtoon strip.
///
/// The strip is a SwiftUI scroll view, which has no zoom and can't be moved by a distance, so this holds on to the
/// `UIScrollView` behind it and magnifies the whole view.
@MainActor
@Observable
final class StripControl {
    private(set) var scale: CGFloat = 1
    private(set) var pan = CGSize.zero
    var isZoomed: Bool { scale > 1 }

    @ObservationIgnored weak var scrollView: UIScrollView?
    @ObservationIgnored private var start: (scale: CGFloat, pan: CGSize, finger: CGFloat)?
    @ObservationIgnored private var link: CADisplayLink?
    @ObservationIgnored private var place: CGFloat = 0
    @ObservationIgnored private var restedAtEnd = 0.0
    /// Points a second.
    @ObservationIgnored var speed: CGFloat = 80
    @ObservationIgnored var onEnd: () -> Void = {}
    /// Pages on screen, and pages that don't have their picture yet.
    @ObservationIgnored private var onScreen: Set<Int> = []
    @ObservationIgnored private var unloaded: Set<Int> = []

    func page(_ index: Int, isVisible: Bool) { if isVisible { onScreen.insert(index) } else { onScreen.remove(index) } }
    func page(_ index: Int, isLoading: Bool) { if isLoading { unloaded.insert(index) } else { unloaded.remove(index) } }
    func forgetPages() { onScreen = []; unloaded = [] }
    /// Scrolling by itself waits rather than run past a spinner.
    var isWaiting: Bool { !onScreen.isDisjoint(with: unloaded) }

    static let largest: CGFloat = 3

    // MARK: Zoom

    /// How far to shift sideways so that the point under the fingers stays there. `finger` is from the middle of the screen.
    static func shift(finger: CGFloat, from pan: CGFloat, scale old: CGFloat, to new: CGFloat, width: CGFloat) -> CGFloat {
        clamp(finger - (finger - pan) * new / old, scale: new, length: width)
    }

    static func clamp(_ pan: CGFloat, scale: CGFloat, length: CGFloat) -> CGFloat {
        let room = max(0, (scale - 1) * length / 2)
        return min(max(pan, -room), room)
    }

    func pinched(_ state: UIGestureRecognizer.State, by factor: CGFloat, at x: CGFloat, size: CGSize) {
        switch state {
        case .began:
            start = (scale, pan, x - size.width / 2)
        case .changed:
            guard let start else { return }
            scale = min(max(start.scale * factor, 1), Self.largest)
            pan.width = Self.shift(finger: start.finger, from: start.pan.width, scale: start.scale, to: scale, width: size.width)
            pan.height = Self.clamp(pan.height, scale: scale, length: size.height)
        default:
            start = nil
            if scale < 1.08 { reset() }
        }
    }

    func toggleZoom(at x: CGFloat, size: CGSize) {
        guard !isZoomed else { return reset() }
        withAnimation(.snappy) {
            scale = 2
            pan.width = Self.shift(finger: x - size.width / 2, from: 0, scale: 1, to: 2, width: size.width)
        }
    }

    func reset() {
        guard isZoomed || pan != .zero else { return }
        withAnimation(.snappy) {
            scale = 1
            pan = .zero
        }
    }

    /// A drag while zoomed in. Up and down is the strip's own scrolling, except at its ends, where a part of it would
    /// otherwise stay out of sight.
    func dragged(by move: CGSize, size: CGSize) {
        guard isZoomed else { return }
        pan.width = Self.clamp(pan.width + move.width, scale: scale, length: size.width)
        guard let view = scrollView else { return }
        let top = -view.adjustedContentInset.top, bottom = lowest(view)
        let atEnd = (view.contentOffset.y <= top + 1 && move.height > 0) || (view.contentOffset.y >= bottom - 1 && move.height < 0)
        let returning = pan.height * move.height < 0
        if atEnd || returning {
            let next = Self.clamp(pan.height + move.height, scale: scale, length: size.height)
            // Going back stops in the middle, from where scrolling takes over.
            pan.height = returning && next * pan.height < 0 ? 0 : next
        }
    }

    // MARK: Scrolling

    private func lowest(_ view: UIScrollView) -> CGFloat {
        max(-view.adjustedContentInset.top, view.contentSize.height + view.adjustedContentInset.bottom - view.bounds.height)
    }

    /// Goes most of a screen up or down, so a line of what was read stays in sight.
    func step(forward: Bool) {
        guard let view = scrollView else { return }
        let distance = view.bounds.height / scale * 0.8 * (forward ? 1 : -1)
        let y = min(max(view.contentOffset.y + distance, -view.adjustedContentInset.top), lowest(view))
        view.setContentOffset(CGPoint(x: view.contentOffset.x, y: y), animated: true)
    }

    func startScrolling() {
        guard link == nil else { return }
        restedAtEnd = 0
        place = scrollView?.contentOffset.y ?? 0
        let link = CADisplayLink(target: Ticker { [weak self] in self?.tick($0) }, selector: #selector(Ticker.tick(_:)))
        link.add(to: .main, forMode: .common)
        self.link = link
    }

    func stopScrolling() {
        link?.invalidate()
        link = nil
    }

    private func tick(_ seconds: Double) {
        guard let view = scrollView, view.window != nil else { return }
        // The finger comes first.
        guard !view.isTracking, !view.isDecelerating, !isWaiting else {
            place = view.contentOffset.y
            return
        }
        // The strip shifts by itself when a page above gets its real height.
        if abs(view.contentOffset.y - place) > 3 { place = view.contentOffset.y }
        let end = lowest(view)
        guard place < end - 0.5 else {
            // Pages that are still loading can make the strip look finished for a moment.
            restedAtEnd += seconds
            if restedAtEnd > 2 {
                restedAtEnd = 0
                onEnd()
            }
            return
        }
        restedAtEnd = 0
        place = min(place + speed / scale * seconds, end)
        view.contentOffset.y = place
    }

    /// A display link keeps its target alive, so it gets this instead of the control.
    private final class Ticker: NSObject {
        let action: @MainActor (Double) -> Void
        init(_ action: @escaping @MainActor (Double) -> Void) { self.action = action }
        @MainActor @objc func tick(_ link: CADisplayLink) { action(min(link.targetTimestamp - link.timestamp, 0.05)) }
    }
}

/// Finds the scroll view it is inside of.
struct ScrollFinder: UIViewRepresentable {
    let control: StripControl

    func makeUIView(context: Context) -> Finder { Finder(control) }
    func updateUIView(_ view: Finder, context: Context) {}

    final class Finder: UIView {
        private let control: StripControl

        init(_ control: StripControl) {
            self.control = control
            super.init(frame: .zero)
            isUserInteractionEnabled = false
        }

        required init?(coder: NSCoder) { fatalError() }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            guard window != nil else { return }
            var parent = superview
            while let view = parent, !(view is UIScrollView) { parent = view.superview }
            if let found = parent as? UIScrollView { control.scrollView = found }
        }
    }
}

/// Pinching and dragging a zoomed strip.
struct StripZoom: ViewModifier {
    let control: StripControl
    let size: CGSize

    func body(content: Content) -> some View {
        content
            .scaleEffect(control.scale)
            .offset(control.pan)
            .gesture(Pinch(control: control, size: size))
            .gesture(Drag(control: control, size: size, on: control.isZoomed))
    }

    /// Both work together with the strip's own scrolling.
    final class Together: NSObject, UIGestureRecognizerDelegate {
        func gestureRecognizer(_ gesture: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool { true }
    }

    private struct Pinch: UIGestureRecognizerRepresentable {
        let control: StripControl
        let size: CGSize

        func makeCoordinator(converter: CoordinateSpaceConverter) -> Together { Together() }

        func makeUIGestureRecognizer(context: Context) -> UIPinchGestureRecognizer {
            let gesture = UIPinchGestureRecognizer()
            gesture.delegate = context.coordinator
            return gesture
        }

        func handleUIGestureRecognizerAction(_ gesture: UIPinchGestureRecognizer, context: Context) {
            control.pinched(gesture.state, by: gesture.scale, at: gesture.location(in: nil).x, size: size)
        }
    }

    private struct Drag: UIGestureRecognizerRepresentable {
        let control: StripControl
        let size: CGSize
        let on: Bool

        func makeCoordinator(converter: CoordinateSpaceConverter) -> Together { Together() }

        func makeUIGestureRecognizer(context: Context) -> UIPanGestureRecognizer {
            let gesture = UIPanGestureRecognizer()
            gesture.maximumNumberOfTouches = 1
            gesture.isEnabled = on
            gesture.delegate = context.coordinator
            return gesture
        }

        func updateUIGestureRecognizer(_ gesture: UIPanGestureRecognizer, context: Context) { gesture.isEnabled = on }

        func handleUIGestureRecognizerAction(_ gesture: UIPanGestureRecognizer, context: Context) {
            guard gesture.state == .changed else { return }
            let move = gesture.translation(in: nil)
            gesture.setTranslation(.zero, in: nil)
            control.dragged(by: CGSize(width: move.x, height: move.y), size: size)
        }
    }
}
