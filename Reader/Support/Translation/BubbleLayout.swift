import Foundation

/// A line of text found on a page. The box is in pixels from the top left.
struct TextLine: Hashable, Sendable {
    var text: String
    var box: CGRect
}

/// A speech bubble or caption with its translation. The box is a part of the page (0 to 1) from the top left.
struct TranslatedBubble: Hashable, Codable, Sendable {
    var box: CGRect
    var original: String
    var text: String
    /// Height of one line of the original, as a part of the page's width.
    var lineHeight: Double
    /// Red, green and blue around the text, 0 to 1.
    var background: [Double]

    var isDark: Bool {
        background.count == 3 && background[0] * 0.299 + background[1] * 0.587 + background[2] * 0.114 < 0.5
    }
}

/// Turns loose lines of text into bubbles.
enum BubbleLayout {
    /// Text in a long strip is tiny next to the strip's height, so it is read in pieces of roughly screen shape.
    /// They overlap by more than a line of text, so every line is whole in at least one of them.
    static func tiles(width: CGFloat, height: CGFloat) -> [CGRect] {
        guard width > 0, height > 0 else { return [] }
        let tile = (width * 1.5).rounded(.up), overlap = (width * 0.25).rounded(.up)
        guard height > tile * 1.2 else { return [CGRect(x: 0, y: 0, width: width, height: height)] }
        var result: [CGRect] = []
        var top: CGFloat = 0
        while true {
            let bottom = min(top + tile, height)
            result.append(CGRect(x: 0, y: top, width: width, height: bottom - top))
            if bottom >= height { return result }
            top = bottom - overlap
        }
    }

    /// Whether a line runs into the edge between two pieces, where it may have been cut in half.
    static func isCut(_ box: CGRect, by tile: CGRect, pageHeight: CGFloat) -> Bool {
        let margin = max(2, tile.height * 0.004)
        return (tile.minY > 0 && box.minY - tile.minY < margin) || (tile.maxY < pageHeight && tile.maxY - box.maxY < margin)
    }

    /// Drops lines that two overlapping pieces both found.
    static func unique(_ lines: [TextLine]) -> [TextLine] {
        var kept: [TextLine] = []
        for line in lines.sorted(by: { area($0.box) > area($1.box) }) {
            let twice = kept.contains { area($0.box.intersection(line.box)) > area(line.box) * 0.5 }
            if !twice { kept.append(line) }
        }
        return kept
    }

    /// Lines that belong to one bubble, each in reading order, from the top of the page to the bottom.
    static func groups(_ lines: [TextLine]) -> [[TextLine]] {
        var owner = Array(lines.indices)
        func root(_ i: Int) -> Int {
            var i = i
            while owner[i] != i { i = owner[i] }
            return i
        }
        for a in lines.indices {
            for b in lines.indices where b > a && belongTogether(lines[a].box, lines[b].box) {
                owner[root(b)] = root(a)
            }
        }
        return Dictionary(grouping: lines.indices, by: root).values
            .map { inReadingOrder($0.map { lines[$0] }) }
            .sorted { ($0[0].box.minY, $0[0].box.minX) < ($1[0].box.minY, $1[0].box.minX) }
    }

    private static func belongTogether(_ a: CGRect, _ b: CGRect) -> Bool {
        let small = min(a.height, b.height), large = max(a.height, b.height)
        // Lettering of one bubble has one size.
        guard small > 0, large / small < 1.8 else { return false }
        let across = min(a.maxX, b.maxX) - max(a.minX, b.minX)
        let down = min(a.maxY, b.maxY) - max(a.minY, b.minY)
        // Pieces of the same line.
        if down > small * 0.5 { return across > -small }
        // Lines under each other.
        return -down < small * 0.9 && across > min(a.width, b.width) * 0.3
    }

    private static func inReadingOrder(_ lines: [TextLine]) -> [TextLine] {
        var rows: [[TextLine]] = []
        for line in lines.sorted(by: { $0.box.midY < $1.box.midY }) {
            if let last = rows.last?.last, line.box.midY - last.box.midY < min(line.box.height, last.box.height) * 0.5 {
                rows[rows.count - 1].append(line)
            } else {
                rows.append([line])
            }
        }
        return rows.flatMap { $0.sorted { $0.box.minX < $1.box.minX } }
    }

    /// Text written in columns, which are read from right to left: each column becomes a line by turning the page.
    static func isColumn(_ line: TextLine) -> Bool { line.text.count > 1 && line.box.height > line.box.width * 1.5 }

    /// `groups` for a page that may have both lines and columns.
    static func groupsWithColumns(_ lines: [TextLine]) -> [[TextLine]] {
        let columns = lines.filter(isColumn).map { line in
            TextLine(text: line.text, box: CGRect(x: line.box.minY, y: -line.box.maxX, width: line.box.height, height: line.box.width))
        }
        let upright = groups(columns).map { group in
            group.map { line in
                TextLine(text: line.text, box: CGRect(x: -line.box.maxY, y: line.box.minX, width: line.box.height, height: line.box.width))
            }
        }
        return groups(lines.filter { !isColumn($0) }) + upright
    }

    /// The area to cover: the text and a little of the bubble around it, inside the page.
    static func cover(_ lines: [TextLine], page: CGSize) -> CGRect {
        guard var box = lines.first?.box else { return .null }
        for line in lines.dropFirst() { box = box.union(line.box) }
        let height = lineHeight(lines)
        return box.insetBy(dx: -height * 0.45, dy: -height * 0.35)
            .intersection(CGRect(x: 0, y: 0, width: page.width, height: page.height))
    }

    static func lineHeight(_ lines: [TextLine]) -> CGFloat {
        lines.map { isColumn($0) ? $0.box.width : $0.box.height }.reduce(0, +) / CGFloat(max(lines.count, 1))
    }

    private static func area(_ rect: CGRect) -> CGFloat { rect.isNull ? 0 : rect.width * rect.height }
}
