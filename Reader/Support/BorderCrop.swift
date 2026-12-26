import CoreGraphics
import UIKit

/// Finds and removes the empty margin around a scanned page.
enum BorderCrop {
    /// Large enough to see thin art near an edge, small enough to be quick.
    private static let side = 256
    /// How far a pixel may be from the margin's colour (of 255), for scans that aren't clean.
    private static let tolerance = 26
    /// Specks: this share of a line may differ and the line still counts as empty.
    private static let specks = 0.012
    /// Never more than this from any one side.
    private static let most = 0.3

    static func cropped(_ image: UIImage) -> UIImage {
        // A turned picture's pixels aren't laid out as it is shown.
        guard image.imageOrientation == .up, let picture = image.cgImage, let area = area(of: picture), let cut = picture.cropping(to: area) else { return image }
        return UIImage(cgImage: cut, scale: image.scale, orientation: .up)
    }

    /// The part to keep, in pixels, or nil when there is no margin worth removing.
    static func area(of picture: CGImage) -> CGRect? {
        let scale = min(1, Double(side) / Double(max(picture.width, picture.height)))
        let width = max(1, Int(Double(picture.width) * scale)), height = max(1, Int(Double(picture.height) * scale))
        guard width > 16, height > 16 else { return nil }
        var pixels = [UInt8](repeating: 255, count: width * height)
        let drawn = pixels.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width,
                                          space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return false }
            context.draw(picture, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard drawn, let kept = area(gray: pixels, width: width, height: height) else { return nil }
        let x = Double(picture.width) / Double(width), y = Double(picture.height) / Double(height)
        return CGRect(x: kept.minX * x, y: kept.minY * y, width: kept.width * x, height: kept.height * y).integral
            .intersection(CGRect(x: 0, y: 0, width: picture.width, height: picture.height))
    }

    /// The same for grey pixels in rows from the top.
    static func area(gray: [UInt8], width: Int, height: Int) -> CGRect? {
        func isEmpty(_ line: some Collection<Int>) -> Bool {
            let values = line.map { Int(gray[$0]) }
            // The colour most of the line has. Only paper and black count as a margin, not a grey tone of the art.
            let middle = values.sorted()[values.count / 2]
            guard middle > 215 || middle < 40 else { return false }
            let different = values.filter { abs($0 - middle) > tolerance }.count
            return Double(different) <= Double(values.count) * specks
        }
        func row(_ y: Int) -> Range<Int> { (y * width)..<((y + 1) * width) }
        func depth(_ limit: Int, _ line: (Int) -> Bool) -> Int { (0..<limit).first { !line($0) } ?? limit }
        let tall = Int(Double(height) * most), wide = Int(Double(width) * most)
        let top = depth(tall) { isEmpty(row($0)) }
        let bottom = depth(tall) { isEmpty(row(height - 1 - $0)) }
        // Columns are only looked at between the empty rows.
        func column(_ x: Int) -> StrideTo<Int> { stride(from: top * width + x, to: (height - bottom) * width, by: width) }
        let left = depth(wide) { isEmpty(Array(column($0))) }
        let right = depth(wide) { isEmpty(Array(column(width - 1 - $0))) }
        // An empty or nearly empty page is meant that way.
        if top == tall, bottom == tall { return nil }
        // A little room stays around the art.
        let (t, b, l, r) = (max(0, top - 2), max(0, bottom - 2), max(0, left - 2), max(0, right - 2))
        guard t + b + l + r > 3 else { return nil }
        return CGRect(x: l, y: t, width: width - l - r, height: height - t - b)
    }
}
