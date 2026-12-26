import UIKit
import Vision

/// Finds foreign text on a page with Apple's on-device text recognition.
enum PageTextReader {
    struct Bubble: Sendable {
        var box: CGRect
        var text: String
        var lineHeight: Double
        var background: [Double]
    }

    /// Recognition is heavy, so pages take turns.
    private static let queue = DispatchQueue(label: "reader.text-recognition", qos: .userInitiated)

    static func bubbles(in image: UIImage, language: PageLanguage = .korean) async throws -> [Bubble] {
        guard let picture = image.cgImage else { return [] }
        return try await withCheckedThrowingContinuation { continuation in
            queue.async {
                continuation.resume(with: Result { try autoreleasepool { try read(picture, language) } })
            }
        }
    }

    private static func read(_ picture: CGImage, _ language: PageLanguage) throws -> [Bubble] {
        let page = CGSize(width: picture.width, height: picture.height)
        var lines: [TextLine] = []
        for tile in BubbleLayout.tiles(width: page.width, height: page.height) {
            guard let piece = picture.cropping(to: tile) else { continue }
            lines += try autoreleasepool { try recognize(piece, language) }
                .map { TextLine(text: $0.text, box: $0.box.offsetBy(dx: tile.minX, dy: tile.minY)) }
                .filter { !BubbleLayout.isCut($0.box, by: tile, pageHeight: page.height) }
        }
        let found = BubbleLayout.unique(lines)
        // Korean is only written in lines, so a tall box there is a single letter or a sound effect.
        let groups = language == .korean ? BubbleLayout.groups(found) : BubbleLayout.groupsWithColumns(found)
        return groups.compactMap { group in
            let text = group.map(\.text).joined(separator: language.separator)
            guard language.isWritten(in: text) else { return nil }
            let cover = BubbleLayout.cover(group, page: page)
            guard cover.width > 0, cover.height > 0 else { return nil }
            return Bubble(
                box: CGRect(x: cover.minX / page.width, y: cover.minY / page.height,
                            width: cover.width / page.width, height: cover.height / page.height),
                text: text,
                lineHeight: Double(BubbleLayout.lineHeight(group) / page.width),
                background: surroundingColor(of: cover, in: picture))
        }
    }

    private static func recognize(_ piece: CGImage, _ language: PageLanguage) throws -> [TextLine] {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.recognitionLanguages = language.recognition
        request.usesLanguageCorrection = true
        request.minimumTextHeight = 0
        try VNImageRequestHandler(cgImage: piece, options: [:]).perform([request])
        let width = CGFloat(piece.width), height = CGFloat(piece.height)
        return (request.results ?? []).compactMap { found in
            guard let best = found.topCandidates(1).first, best.confidence >= 0.3 else { return nil }
            // Vision counts from the bottom left.
            let box = found.boundingBox
            return TextLine(text: best.string, box: CGRect(
                x: box.minX * width, y: (1 - box.maxY) * height, width: box.width * width, height: box.height * height))
        }
    }

    /// The usual colour along the edge of an area: the inside of the bubble, not its lettering.
    private static func surroundingColor(of area: CGRect, in picture: CGImage) -> [Double] {
        let white = [1.0, 1.0, 1.0]
        let side = 16
        var pixels = [UInt8](repeating: 255, count: side * side * 4)
        guard let piece = picture.cropping(to: area) else { return white }
        let drawn = pixels.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(
                data: buffer.baseAddress, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side * 4,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return false }
            context.draw(piece, in: CGRect(x: 0, y: 0, width: side, height: side))
            return true
        }
        guard drawn else { return white }
        let edge = (0..<side * side).filter { i in
            let x = i % side, y = i / side
            return x == 0 || y == 0 || x == side - 1 || y == side - 1
        }
        return (0..<3).map { channel in
            let values = edge.map { pixels[$0 * 4 + channel] }.sorted()
            return Double(values[values.count / 2]) / 255
        }
    }
}
