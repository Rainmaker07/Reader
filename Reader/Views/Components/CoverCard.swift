import SwiftUI

/// Paperback-style cover tile: artwork with the title over a soft gradient.
struct CoverCard: View {
    let title: String
    let coverURL: URL?
    var sourceId: String?
    var subtitle: String?
    var badge: Int = 0
    /// Set for a library title, so its cover is kept on the device.
    var saved: Manga?
    /// Shown instead of the cover at `coverURL`.
    var picture: UIImage?
    /// Colours of its tags.
    var dots: [Color] = []

    var body: some View {
        Color.clear
            .aspectRatio(2.0 / 3.0, contentMode: .fit)
            .overlay {
                if let picture {
                    Image(uiImage: picture).resizable().aspectRatio(contentMode: .fill)
                } else {
                    RemoteImage(url: coverURL, sourceId: sourceId, saved: saved)
                }
            }
            .overlay(alignment: .bottom) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(.footnote.weight(.semibold))
                        .lineLimit(2)
                    if let subtitle, !subtitle.isEmpty {
                        Text(subtitle)
                            .font(.caption2)
                            .lineLimit(1)
                            .opacity(0.8)
                    }
                }
                .foregroundStyle(.white)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 8)
                .padding(.top, 28)
                .padding(.bottom, 8)
                .background(
                    LinearGradient(colors: [.clear, .black.opacity(0.75)], startPoint: .top, endPoint: .bottom)
                )
            }
            .overlay(alignment: .topLeading) {
                if !dots.isEmpty {
                    HStack(spacing: 4) {
                        ForEach(dots.indices, id: \.self) { index in
                            Circle().fill(dots[index]).strokeBorder(.white, lineWidth: 1.5).frame(width: 11, height: 11)
                        }
                    }
                    .padding(8)
                }
            }
            .overlay(alignment: .topTrailing) {
                if badge > 0 {
                    Text("\(badge)")
                        .font(.caption2.weight(.bold).monospacedDigit())
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .foregroundStyle(.white)
                        // Solid rather than glass: a glass badge on every cover is what makes a full grid scroll unevenly.
                        .background(Color.accentColor.gradient, in: .capsule)
                        .padding(6)
                }
            }
            .clipShape(.rect(cornerRadius: 14, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .strokeBorder(.white.opacity(0.08), lineWidth: 1)
            }
            // Cast by a plain shape, which is far cheaper to draw than the shadow of the whole card.
            .background {
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(Color(.systemBackground))
                    .shadow(color: .black.opacity(0.15), radius: 6, y: 3)
            }
            .contentShape(.rect(cornerRadius: 14))
    }
}

struct SourceIcon: View {
    let info: SourceInfo
    var size: CGFloat = 36

    var body: some View {
        Group {
            if info.id == LocalSource.sourceId {
                Image(systemName: "internaldrive.fill")
                    .font(.system(size: size * 0.45, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: size, height: size)
                    .background(Color.accentColor.gradient)
            } else if let url = info.iconURL {
                RemoteImage(url: url, maxDimension: 128)
                    .frame(width: size, height: size)
            } else {
                Text(String(info.name.prefix(1)))
                    .font(.system(size: size * 0.45, weight: .bold, design: .rounded))
                    .foregroundStyle(.white)
                    .frame(width: size, height: size)
                    .background(Color.secondary.gradient)
            }
        }
        .clipShape(.rect(cornerRadius: size * 0.24, style: .continuous))
    }
}

struct KindBadge: View {
    let kind: SourceKind
    var body: some View {
        Text(kind.label)
            .font(.caption2.weight(.semibold))
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(.fill.secondary, in: .capsule)
            .foregroundStyle(.secondary)
    }
}

/// Wrapping row of tag capsules.
struct TagFlow: View {
    let tags: [String]
    var limit = 5
    @State private var expanded = false

    private var shown: [String] { expanded ? tags : Array(tags.prefix(limit)) }

    var body: some View {
        FlowLayout(spacing: 6) {
            ForEach(shown, id: \.self) { tag in
                Text(tag)
                    .font(.caption.weight(.medium))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .glassEffect(.regular, in: .capsule)
            }
            if tags.count > limit {
                Button(expanded ? "Show less" : "Show \(tags.count - limit) more") {
                    withAnimation(.snappy) { expanded.toggle() }
                }
                .font(.caption.weight(.semibold))
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .foregroundStyle(.tint)
            }
        }
    }
}

struct FlowLayout: Layout {
    var spacing: CGFloat = 8

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? .infinity
        var x: CGFloat = 0, y: CGFloat = 0, rowHeight: CGFloat = 0, maxX: CGFloat = 0
        for view in subviews {
            let size = view.sizeThatFits(.unspecified)
            if x + size.width > width, x > 0 { x = 0; y += rowHeight + spacing; rowHeight = 0 }
            x += size.width + spacing
            maxX = max(maxX, x - spacing)
            rowHeight = max(rowHeight, size.height)
        }
        return CGSize(width: maxX, height: y + rowHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX, y = bounds.minY, rowHeight: CGFloat = 0
        for view in subviews {
            let size = view.sizeThatFits(.unspecified)
            if x + size.width > bounds.maxX, x > bounds.minX { x = bounds.minX; y += rowHeight + spacing; rowHeight = 0 }
            view.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(size))
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
        }
    }
}
