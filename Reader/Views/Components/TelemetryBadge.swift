import SwiftUI

/// A small tag shown next to a source that sends telemetry or other data to servers outside its own site.
struct TelemetryBadge: View {
    let sourceId: String
    private let watch = TelemetryWatch.shared

    var body: some View {
        let level = watch.level(for: sourceId)
        if level != .none {
            let color: Color = level == .inCode ? .yellow : .orange
            Label(level.title, systemImage: level == .inCode ? "eye" : "antenna.radiowaves.left.and.right")
                .font(.caption2.weight(.semibold))
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(color.opacity(0.18), in: .capsule)
                .foregroundStyle(color == .yellow ? Color.orange : color)
        }
    }
}
