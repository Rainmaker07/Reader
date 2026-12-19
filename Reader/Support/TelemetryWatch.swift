import Foundation
import Observation

/// What is known about one address an extension talks to.
enum TelemetryKind: String, Codable, Sendable {
    /// Seen sending to an address that looks like analytics or telemetry.
    case telemetry
    /// Seen sending data (POST, PUT…) to another site.
    case dataSent
    /// An analytics or telemetry address appears in the extension's code; not seen used yet.
    case inCode

    var rank: Int {
        switch self {
        case .telemetry: 0
        case .dataSent: 1
        case .inCode: 2
        }
    }

    var summary: String {
        switch self {
        case .telemetry: "Sent data to an analytics or telemetry address"
        case .dataSent: "Sent data to another site"
        case .inCode: "Address found in its code, not seen used yet"
        }
    }
}

struct TelemetryFinding: Codable, Hashable, Identifiable, Sendable {
    var host: String
    var kind: TelemetryKind
    /// What was seen, e.g. "POST /log".
    var example: String?
    var id: String { host }
}

/// The most serious thing known about a source.
enum TelemetryLevel: Int, Comparable, Sendable {
    case none, inCode, dataSent, telemetry
    static func < (a: TelemetryLevel, b: TelemetryLevel) -> Bool { a.rawValue < b.rawValue }

    var title: String {
        switch self {
        case .none: "None seen"
        case .inCode: "Possible telemetry"
        case .dataSent: "Sends data"
        case .telemetry: "Telemetry"
        }
    }
}

/// The rules for spotting telemetry. Pure functions, so they can be tested.
enum TelemetryRules {
    private static let hostWords = [
        "telemetry", "analytics", "metrics", "tracking", "tracker", "beacon", "sentry", "posthog", "mixpanel",
        "amplitude", "statcounter", "plausible", "umami", "datadog", "bugsnag", "crashlytics", "googletagmanager",
        "google-analytics", "segment.io", "segment.com", "hotjar", "clarity.ms",
    ]
    private static let pathWords = try! NSRegularExpression(
        pattern: "/(telemetry|analytics|metrics|track(ing)?|beacon|collect|pixel|event|events|log|logs|ping)(/|$)",
        options: [.caseInsensitive])
    /// Stricter than `pathWords`: for text found in code, where "/log" could just as well be a page.
    private static let strictPathWords = try! NSRegularExpression(
        pattern: "/(telemetry|analytics|metrics|track(ing)?|beacon|collect)(/|$)", options: [.caseInsensitive])

    /// Hosting domains shared by many unrelated sites: the site is the label before them.
    private static let sharedSuffixes = [
        "workers.dev", "pages.dev", "github.io", "vercel.app", "netlify.app", "herokuapp.com", "web.app", "firebaseapp.com",
        "onrender.com", "fly.dev", "amazonaws.com", "cloudfront.net", "azurewebsites.net", "appspot.com", "ngrok.io",
    ]

    /// The part of a host that identifies who runs it ("api.example.co.uk" → "example.co.uk").
    static func registrable(_ host: String) -> String {
        let host = host.lowercased()
        let parts = host.split(separator: ".").map(String.init)
        guard parts.count > 2 else { return host }
        if let suffix = sharedSuffixes.first(where: { host == $0 || host.hasSuffix("." + $0) }) {
            let depth = suffix.split(separator: ".").count + 1
            return parts.suffix(depth).joined(separator: ".")
        }
        let secondLevel: Set<String> = ["co", "com", "org", "net", "gov", "ac", "edu"]
        let twoLetterTLD = parts[parts.count - 1].count == 2 && secondLevel.contains(parts[parts.count - 2])
        return parts.suffix(twoLetterTLD ? 3 : 2).joined(separator: ".")
    }

    static func isSameSite(_ a: String, _ b: String) -> Bool { registrable(a) == registrable(b) }

    private static func matches(_ regex: NSRegularExpression, _ text: String) -> Bool {
        regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
    }

    static func looksLikeTelemetry(host: String, path: String, strict: Bool = false) -> Bool {
        let host = host.lowercased()
        if hostWords.contains(where: { host.contains($0) }) { return true }
        return matches(strict ? strictPathWords : pathWords, path)
    }

    /// What a request says about its source, or nil when it is ordinary traffic.
    /// Only requests to a site other than the source's own count; with no known own site nothing is judged.
    static func classify(method: String, host: String, path: String, ownHosts: [String]) -> TelemetryKind? {
        guard !ownHosts.isEmpty, !ownHosts.contains(where: { isSameSite($0, host) }) else { return nil }
        if looksLikeTelemetry(host: host, path: path) { return .telemetry }
        return ["POST", "PUT", "PATCH", "DELETE"].contains(method.uppercased()) ? .dataSent : nil
    }

    /// Analytics or telemetry addresses written in an extension's code.
    static func hosts(inCode text: String, ownHost: String?) -> [TelemetryFinding] {
        guard let regex = try? NSRegularExpression(pattern: "https?://[A-Za-z0-9._~:/?#@!$&*+,;=%-]+") else { return [] }
        var found: [String: TelemetryFinding] = [:]
        for match in regex.matches(in: text, range: NSRange(text.startIndex..., in: text)).prefix(2000) {
            guard let range = Range(match.range, in: text), let url = URL(string: String(text[range])),
                  let host = url.host()?.lowercased() else { continue }
            if let ownHost, isSameSite(ownHost, host) { continue }
            guard looksLikeTelemetry(host: host, path: url.path, strict: true) else { continue }
            found[host] = TelemetryFinding(host: host, kind: .inCode,
                                           example: url.path.isEmpty || url.path == "/" ? nil : url.path)
        }
        return found.values.sorted { $0.host < $1.host }
    }

    static let findingsKey = "privacy.telemetry.findings"
    static let scannedKey = "privacy.telemetry.scanned"
}

/// Notes which extensions send data to servers other than their own site, and which ones phone home with telemetry.
///
/// Two kinds of evidence are kept per source:
/// - Requests it actually made (seen while the app ran): a request to another site that looks like analytics or
///   telemetry, or any POST/PUT to another site.
/// - Addresses written in its code that look like analytics or telemetry (checked once per version when it loads).
///
/// Only host names and the request path are stored, never what was sent. Findings survive restarts until cleared.
@MainActor
@Observable
final class TelemetryWatch {
    static let shared = TelemetryWatch()

    private var store: [String: [TelemetryFinding]]

    private init() {
        let data = UserDefaults.standard.data(forKey: TelemetryRules.findingsKey)
        store = data.flatMap { try? JSONDecoder().decode([String: [TelemetryFinding]].self, from: $0) } ?? [:]
    }

    // MARK: Reading

    func findings(for sourceId: String) -> [TelemetryFinding] {
        (store[sourceId] ?? []).sorted { ($0.kind.rank, $0.host) < ($1.kind.rank, $1.host) }
    }

    func level(for sourceId: String) -> TelemetryLevel {
        guard let best = (store[sourceId] ?? []).map(\.kind.rank).min() else { return .none }
        switch best {
        case 0: return .telemetry
        case 1: return .dataSent
        default: return .inCode
        }
    }

    func clear(_ sourceId: String) {
        store[sourceId] = nil
        persist()
        // Let the code scan run again for the installed version.
        var scanned = UserDefaults.standard.dictionary(forKey: TelemetryRules.scannedKey) as? [String: String] ?? [:]
        scanned[sourceId] = nil
        UserDefaults.standard.set(scanned, forKey: TelemetryRules.scannedKey)
    }

    // MARK: Recording

    /// Called for every request a source's code makes (from any thread).
    nonisolated static func noteRequest(sourceId: String, method: String, url: String) {
        guard method != "?", let parsed = URL(string: url), let host = parsed.host()?.lowercased() else { return }
        let path = parsed.path
        Task { @MainActor in shared.observe(sourceId: sourceId, method: method.uppercased(), host: host, path: path) }
    }

    private func observe(sourceId: String, method: String, host: String, path: String) {
        guard let kind = TelemetryRules.classify(method: method, host: host, path: path, ownHosts: ownHosts(for: sourceId)) else { return }
        add(TelemetryFinding(host: host, kind: kind, example: "\(method) \(path.isEmpty ? "/" : path)"), to: sourceId)
    }

    private func ownHosts(for sourceId: String) -> [String] {
        var hosts: [String] = []
        let manager = SourceManager.shared
        if let site = manager.source(id: sourceId)?.info.website?.host() { hosts.append(site) }
        if let site = manager.installed.first(where: { $0.info.id == sourceId })?.info.website?.host() { hosts.append(site) }
        if let learned = SiteMemory.learned(sourceId)?.host() { hosts.append(learned) }
        return hosts
    }

    private func add(_ finding: TelemetryFinding, to sourceId: String) {
        var list = store[sourceId] ?? []
        if let index = list.firstIndex(where: { $0.host == finding.host }) {
            // Keep the more serious of the two.
            guard finding.kind.rank < list[index].kind.rank else { return }
            list[index] = finding
        } else {
            list.append(finding)
        }
        store[sourceId] = list
        persist()
    }

    private func persist() {
        if let data = try? JSONEncoder().encode(store) { UserDefaults.standard.set(data, forKey: TelemetryRules.findingsKey) }
    }

    // MARK: Looking through the code

    /// Looks for analytics or telemetry addresses in an extension's code, once per version.
    nonisolated static func scan(sourceId: String, version: String, website: URL?, code: Data) {
        let scanned = UserDefaults.standard.dictionary(forKey: TelemetryRules.scannedKey) as? [String: String] ?? [:]
        guard scanned[sourceId] != version else { return }
        let ownHost = website?.host()
        Task.detached(priority: .utility) {
            let found = TelemetryRules.hosts(inCode: String(decoding: code, as: UTF8.self), ownHost: ownHost)
            await MainActor.run {
                for finding in found { TelemetryWatch.shared.add(finding, to: sourceId) }
                var scanned = UserDefaults.standard.dictionary(forKey: TelemetryRules.scannedKey) as? [String: String] ?? [:]
                scanned[sourceId] = version
                UserDefaults.standard.set(scanned, forKey: TelemetryRules.scannedKey)
            }
        }
    }
}
