import CryptoKit
import Foundation
import UIKit

/// Covers of library titles, kept on the device so they are there the moment the library opens.
///
/// One file per title (not per address), so a title whose cover moved still shows the old one until the new one is in.
/// They live in Application Support, which iOS doesn't empty by itself like Caches. With library encryption on they are
/// sealed like the rest of the library.
enum CoverStore {
    struct Record: Codable, Equatable, Sendable {
        var url: String
        /// Of the file as the site sent it, to tell whether the cover changed.
        var digest: String
        /// A screen-sized copy.
        var image: Data
        /// The longest side it was made for. Older ones don't say, and were all made for 600.
        var size: CGFloat?

        var pixels: CGFloat { size ?? 600 }
    }

    private static let root: URL = {
        var url = URL.applicationSupportDirectory.appending(path: "Covers", directoryHint: .isDirectory)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        // They can be downloaded again, so they don't belong in the device backup.
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? url.setResourceValues(values)
        return url
    }()

    /// A kept cover, decoded. Without a picture it means that none is kept, so the disk isn't asked again.
    private final class Kept {
        let picture: UIImage?
        let url: URL?
        let size: CGFloat
        init(_ picture: UIImage?, _ url: URL?, _ size: CGFloat) {
            self.picture = picture
            self.url = url
            self.size = size
        }
    }

    /// Lists build their rows again on every redraw, so reading and decoding happens once per title.
    nonisolated(unsafe) private static let memory: NSCache<NSString, Kept> = {
        let c = NSCache<NSString, Kept>()
        c.totalCostLimit = 64 << 20
        return c
    }()

    /// The kept cover of a title and the address it came from, ready for the first frame.
    static func picture(for mangaKey: String, maxDimension: CGFloat) -> (picture: UIImage, url: URL?, size: CGFloat)? {
        let name = mangaKey as NSString
        let kept: Kept
        if let known = memory.object(forKey: name) {
            kept = known
        } else {
            let record = load(mangaKey)
            let picture = record.flatMap { try? ImageLoader.decode($0.image, maxDimension: maxDimension) }
            kept = Kept(picture, record.flatMap { URL(string: $0.url) }, record?.pixels ?? 0)
            memory.setObject(kept, forKey: name, cost: picture.map { Int($0.size.width * $0.size.height * 4) } ?? 0)
        }
        return kept.picture.map { ($0, kept.url, kept.size) }
    }

    /// Drops what was read, for when the library locks or unlocks: which covers can be opened changes with it.
    static func forgetPictures() { memory.removeAllObjects() }

    /// Addresses already compared with the site since the app started.
    @MainActor static var checked: Set<String> = []

    static func digest(_ data: Data) -> String {
        SHA256.hash(data: data).prefix(16).map { String(format: "%02x", $0) }.joined()
    }

    private static func file(_ mangaKey: String) -> URL {
        root.appending(path: "\(digest(Data(mangaKey.utf8))).cover")
    }

    static func load(_ mangaKey: String) -> Record? {
        guard let data = try? FileVault.read(file(mangaKey)) else { return nil }
        return try? PropertyListDecoder().decode(Record.self, from: data)
    }

    static func save(_ record: Record, for mangaKey: String, sealing: FileVault.Sealing?) {
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        guard let data = try? encoder.encode(record) else { return }
        try? FileVault.write(data, to: file(mangaKey), sealing: sealing)
        memory.removeObject(forKey: mangaKey as NSString)
    }

    @MainActor
    static func remove(_ mangaKey: String) {
        try? FileManager.default.removeItem(at: file(mangaKey))
        memory.removeObject(forKey: mangaKey as NSString)
        checked = checked.filter { !$0.hasPrefix("\(mangaKey)|") }
    }

    @MainActor
    static func removeAll() {
        try? FileManager.default.removeItem(at: root)
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        forgetPictures()
        checked = []
    }
}
