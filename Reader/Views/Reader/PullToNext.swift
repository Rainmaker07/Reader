import SwiftUI

/// How far the reader has been pulled past the end of a chapter, from 0 to 1. Its own object, so that a pull
/// only redraws the ring and not every page.
@MainActor
@Observable
final class PullState {
    var progress = 0.0
    var armed: Bool { progress >= 1 }
}

enum PullToNext {
    /// Points past the end. Scroll views resist more the further they are pulled, so this takes a deliberate pull.
    static let distance: CGFloat = 78

    /// How far a scroll view is pulled past its end.
    ///
    /// `eitherSide` is for the last page of a paged chapter read sideways: which side is the end depends on the
    /// reading direction, and the other side can't be pulled there.
    static func overshoot(offset: CGFloat, container: CGFloat, content: CGFloat, before: CGFloat, after: CGFloat,
                          eitherSide: Bool) -> CGFloat {
        let furthest = max(content + after - container, -before)
        let end = offset - furthest
        return max(0, eitherSide ? max(end, -before - offset) : end)
    }

    static func overshoot(_ g: ScrollGeometry, vertical: Bool) -> CGFloat {
        vertical
            ? overshoot(offset: g.contentOffset.y, container: g.containerSize.height, content: g.contentSize.height,
                        before: g.contentInsets.top, after: g.contentInsets.bottom, eitherSide: false)
            : overshoot(offset: g.contentOffset.x, container: g.containerSize.width, content: g.contentSize.width,
                        before: g.contentInsets.leading, after: g.contentInsets.trailing, eitherSide: true)
    }

    /// From 0 to 1, in steps, so it isn't reported for every single point.
    static func progress(_ geometry: ScrollGeometry, vertical: Bool) -> Double {
        let pulled = Double(overshoot(geometry, vertical: vertical) / distance)
        return min(1, (pulled * 25).rounded(.down) / 25)
    }
}

/// Opens what comes next when the reader is pulled past the end and let go.
struct PullToNextModifier: ViewModifier {
    let vertical: Bool
    /// False on every page but the last, and when nothing comes next.
    let enabled: Bool
    let pull: PullState
    let action: () -> Void

    func body(content: Content) -> some View {
        let vertical = vertical
        content
            .scrollBounceBehavior(.always, axes: vertical ? .vertical : .horizontal)
            .onScrollGeometryChange(for: Double.self) { geometry in
                PullToNext.progress(geometry, vertical: vertical)
            } action: { _, progress in
                let shown = enabled ? progress : 0
                if pull.progress != shown { pull.progress = shown }
            }
            .onScrollPhaseChange { old, new, context in
                guard enabled, old == .interacting, new != .interacting,
                      PullToNext.overshoot(context.geometry, vertical: vertical) >= PullToNext.distance else { return }
                pull.progress = 0
                action()
            }
    }
}

/// The ring that fills while pulling, with what comes next.
struct PullHint: View {
    let pull: PullState
    let title: String
    let symbol: String
    /// Inside a webtoon the hint is the end of the strip; over pages it only shows while pulling.
    let inStrip: Bool

    var body: some View {
        Group {
            if inStrip {
                VStack(spacing: 10) {
                    ring.frame(width: 52, height: 52)
                    text(alignment: .center)
                }
            } else {
                HStack(spacing: 12) {
                    ring.frame(width: 34, height: 34)
                    text(alignment: .leading)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                .glassEffect(.regular, in: .capsule)
                .opacity(min(1, pull.progress * 3))
            }
        }
        .foregroundStyle(.white)
        .sensoryFeedback(.impact, trigger: pull.armed) { _, armed in armed }
        .allowsHitTesting(false)
    }

    private var ring: some View {
        ZStack {
            Circle().stroke(.white.opacity(0.2), lineWidth: 3)
            Circle().trim(from: 0, to: pull.progress)
                .stroke(Color.accentColor, style: StrokeStyle(lineWidth: 3, lineCap: .round))
                .rotationEffect(.degrees(-90))
            Image(systemName: symbol).font(.footnote.weight(.bold))
                .foregroundStyle(pull.armed ? Color.accentColor : Color.white)
        }
    }

    private func text(alignment: HorizontalAlignment) -> some View {
        VStack(alignment: alignment, spacing: 2) {
            Text(pull.armed ? "Let go to continue" : "Keep pulling to continue").font(.subheadline.weight(.semibold))
            Text(title).font(.caption).foregroundStyle(.white.opacity(0.7)).lineLimit(1)
        }
    }
}
