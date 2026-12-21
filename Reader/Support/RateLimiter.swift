import Foundation

/// Keeps the app polite to the sites sources talk to, so users don't get blocked.
///
/// Every request waits for a slot per host: a limited number run at once and their starts are spaced out.
/// Sources can ask for a slower pace (Aidoku's `set_rate_limit`), and a `429 Too Many Requests` answer
/// pauses the host and retries after the server's `Retry-After` time.
actor RateLimiter {
    static let shared = RateLimiter()

    enum Mode: String, CaseIterable, Identifiable, Sendable {
        case normal, gentle, off
        var id: String { rawValue }
        var label: String {
            switch self {
            case .normal: "Normal"
            case .gentle: "Gentle"
            case .off: "Off"
            }
        }
        var detail: String {
            switch self {
            case .normal: "Up to 6 requests per second to one site."
            case .gentle: "Up to 2 requests per second. Best for sites that block quickly."
            case .off: "No limit. Sites may block you."
            }
        }
        var perSecond: Double {
            switch self {
            case .normal: 6
            case .gentle: 2
            case .off: .infinity
            }
        }
        /// Images are plain CDN downloads, so they get their own wider pool and aren't spaced out.
        var maxConcurrentImages: Int {
            switch self {
            case .normal: 10
            case .gentle: 4
            case .off: .max
            }
        }
        var maxConcurrent: Int {
            switch self {
            case .normal: 6
            case .gentle: 3
            case .off: .max
            }
        }
    }

    static let defaultsKey = "network.rateLimit"

    nonisolated static var mode: Mode {
        Mode(rawValue: UserDefaults.standard.string(forKey: defaultsKey) ?? "") ?? .normal
    }

    private var nextSlot: [String: Date] = [:]
    private var active: [String: Int] = [:]
    private var waiting: [String: [CheckedContinuation<Void, Never>]] = [:]
    private var blockedUntil: [String: Date] = [:]
    /// Minimum spacing requested by sources, per host.
    private var sourceInterval: [String: TimeInterval] = [:]

    /// Waits until a request to `host` may start. When it returns true a slot was taken: give it back with `release`.
    func acquire(_ host: String, minInterval: TimeInterval? = nil, image: Bool = false) async -> Bool {
        let mode = Self.mode
        if !image, let minInterval, minInterval > 0 { sourceInterval[host] = min(minInterval, 60) }
        guard mode != .off else { return false }

        let key = image ? host + "#img" : host
        let limit = image ? mode.maxConcurrentImages : mode.maxConcurrent
        if active[key, default: 0] >= limit {
            // `release` hands its slot straight to the first in line, so nobody can jump the queue.
            await withCheckedContinuation { waiting[key, default: []].append($0) }
        } else {
            active[key, default: 0] += 1
        }

        let now = Date()
        var start = max(now, blockedUntil[host] ?? now)
        if !image {
            let interval = max(1 / mode.perSecond, sourceInterval[host] ?? 0)
            start = max(start, nextSlot[host] ?? now)
            nextSlot[host] = start.addingTimeInterval(interval)
        }
        let delay = start.timeIntervalSince(now)
        if delay > 0 { try? await Task.sleep(for: .seconds(delay)) }
        return true
    }

    func release(_ host: String, image: Bool = false) {
        let key = image ? host + "#img" : host
        if let next = waiting[key]?.first {
            waiting[key]?.removeFirst()
            next.resume()
        } else if let count = active[key], count > 0 {
            active[key] = count - 1
        }
    }

    /// Pauses every new request to `host` for `seconds` (after a 429).
    func penalize(_ host: String, seconds: TimeInterval) {
        let until = Date().addingTimeInterval(min(max(seconds, 1), 30))
        blockedUntil[host] = max(blockedUntil[host] ?? .distantPast, until)
    }

    /// Seconds to wait according to a `Retry-After` header (a number of seconds or an HTTP date).
    nonisolated static func retryAfter(_ headers: [String: String]) -> TimeInterval? {
        guard let value = headers.first(where: { $0.key.lowercased() == "retry-after" })?.value
            .trimmingCharacters(in: .whitespaces) else { return nil }
        if let seconds = TimeInterval(value) { return seconds }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "GMT")
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        return formatter.date(from: value).map { max(0, $0.timeIntervalSinceNow) }
    }
}

/// Remembers which site each extension talks to, for extensions that don't list a website.
/// Lets "Open Website" and "Clear Cookies" work for every source once it has made a request.
enum SiteMemory {
    private static let key = "sources.learnedSites"
    private static let lock = NSLock()
    /// Read from disk once: this is asked for on every request a source makes.
    nonisolated(unsafe) private static var sites: [String: String] =
        UserDefaults.standard.dictionary(forKey: key) as? [String: String] ?? [:]

    /// Called for each request a source makes (from any thread). The first site it contacts is kept.
    static func note(_ sourceId: String, url: URL) {
        lock.lock()
        defer { lock.unlock() }
        guard sites[sourceId] == nil, let scheme = url.scheme?.lowercased(), scheme.hasPrefix("http"), let host = url.host() else { return }
        sites[sourceId] = "\(scheme)://\(host)/"
        UserDefaults.standard.set(sites, forKey: key)
    }

    static func learned(_ sourceId: String) -> URL? {
        lock.lock()
        defer { lock.unlock() }
        return sites[sourceId].flatMap(URL.init(string:))
    }

    /// The site a source declares, or the one it was seen using.
    static func website(for info: SourceInfo) -> URL? {
        info.website ?? learned(info.id)
    }
}
