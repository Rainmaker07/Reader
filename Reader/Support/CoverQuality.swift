import Foundation
import Observation

/// How sharp covers are.
enum CoverQuality: String, CaseIterable, Identifiable, Sendable {
    case saver, standard, high

    var id: String { rawValue }

    var label: String {
        switch self {
        case .saver: "Data Saver"
        case .standard: "Standard"
        case .high: "High"
        }
    }

    /// The longest side of a cover, in pixels.
    var dimension: CGFloat {
        switch self {
        case .saver: 300
        case .standard: 600
        case .high: 1200
        }
    }
}

/// The chosen quality. Covers on screen follow it right away.
@MainActor
@Observable
final class CoverSettings {
    static let shared = CoverSettings()
    private static let key = "covers.quality"

    var quality: CoverQuality {
        didSet { UserDefaults.standard.set(quality.rawValue, forKey: Self.key) }
    }

    /// After a backup brought its settings.
    func reload() {
        let saved = CoverQuality(rawValue: UserDefaults.standard.string(forKey: Self.key) ?? "") ?? .standard
        if quality != saved { quality = saved }
    }

    private init() {
        quality = CoverQuality(rawValue: UserDefaults.standard.string(forKey: Self.key) ?? "") ?? .standard
    }
}

/// Some sites offer the same cover in several sizes, told apart by the address. An address made here is a guess that may
/// not exist, so the one the source gave is always the fallback.
enum CoverAddress {
    enum Size { case small, large, original }

    /// The address of another size, or nil when the site isn't known to have one.
    static func variant(of url: URL, _ size: Size) -> URL? {
        guard let host = url.host()?.lowercased(), url.scheme?.hasPrefix("http") == true,
              var parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        let path = parts.percentEncodedPath
        if host == "mangadex.org" || host.hasSuffix(".mangadex.org") {
            // ".../name.jpg", and ".../name.jpg.256.jpg" and ".../name.jpg.512.jpg" for the smaller ones.
            guard let match = path.wholeMatch(of: #/(/covers/[^/]+/[^/]+?\.(?:jpe?g|png|gif|webp))(\.(?:256|512)\.jpg)?/#.ignoresCase()) else { return nil }
            let base = String(match.1)
            switch size {
            case .small: parts.percentEncodedPath = base + ".256.jpg"
            // Never smaller than what the source asked for.
            case .large: parts.percentEncodedPath = match.2 == nil ? path : base + ".512.jpg"
            case .original: parts.percentEncodedPath = base
            }
        } else {
            guard size != .small else { return nil }
            if host == "cdn.myanimelist.net" {
                // "123.jpg", "123t.jpg" (tiny) and "123l.jpg" (large).
                parts.percentEncodedPath = path.replacing(#/\/(\d+)t?\.(jpg|webp)$/#) { "/\($0.1)l.\($0.2)" }
            } else if host.hasSuffix(".anilist.co") {
                parts.percentEncodedPath = path.replacing(#/\/cover\/(?:small|medium)\//#, with: "/cover/large/")
            } else {
                // WordPress keeps the upload next to its scaled copies: "name.jpg" and "name-193x278.jpg".
                if path.contains("/wp-content/uploads/") {
                    parts.percentEncodedPath = path.replacing(#/-\d{2,4}x\d{2,4}(\.(?:jpe?g|png|webp|avif))$/#.ignoresCase()) { $0.1 }
                }
                // Its image servers scale to the size asked for in the address.
                if host.wholeMatch(of: #/i[0-3]\.wp\.com/#) != nil, let items = parts.percentEncodedQueryItems {
                    let kept = items.filter { !["w", "h", "resize", "fit", "crop", "quality"].contains($0.name) }
                    parts.percentEncodedQueryItems = kept.isEmpty ? nil : kept
                }
            }
        }
        guard let result = parts.url, result != url else { return nil }
        return result
    }

    /// Addresses that turned out not to exist, so they aren't asked for again and again.
    @MainActor private static var missing: Set<URL> = []

    /// Loads another size, or the address itself when that fails.
    @MainActor
    static func load<T>(_ url: URL, preferring size: Size?, _ body: @MainActor (URL) async throws -> T) async throws -> T {
        guard let size, let other = variant(of: url, size), !missing.contains(other) else { return try await body(url) }
        do {
            return try await body(other)
        } catch {
            try Task.checkCancellation()
            let result = try await body(url)
            // Only now is it clear that the address was the problem, and not the connection.
            missing.insert(other)
            return result
        }
    }
}
