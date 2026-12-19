import Foundation

/// The last requests each source made, kept in memory only (gone when the app closes) so a failing source can be diagnosed.
/// Headers and cookies are never stored.
final class RequestLog: @unchecked Sendable {
    static let shared = RequestLog()

    struct Entry: Identifiable, Sendable {
        let id = UUID()
        let date = Date.now
        var method: String
        var url: String
        var status: Int?
        var requestBody: String?
        var response: String?
        var error: String?
    }

    private let lock = NSLock()
    private var entries: [String: [Entry]] = [:]

    func add(_ sourceId: String, method: String, url: String, status: Int?, body: String?, response: String?, error: String? = nil) {
        func clip(_ text: String?, _ limit: Int) -> String? {
            guard let text, !text.isEmpty else { return nil }
            return text.count > limit ? String(text.prefix(limit)) + "…" : text
        }
        TelemetryWatch.noteRequest(sourceId: sourceId, method: method, url: url)
        let entry = Entry(method: method, url: url, status: status, requestBody: clip(body, 400),
                          response: clip(response, 600), error: error)
        lock.lock()
        var list = entries[sourceId, default: []]
        list.append(entry)
        if list.count > 40 { list.removeFirst(list.count - 40) }
        entries[sourceId] = list
        lock.unlock()
    }

    func entries(for sourceId: String) -> [Entry] {
        lock.lock()
        defer { lock.unlock() }
        return (entries[sourceId] ?? []).reversed()
    }

    func clear(_ sourceId: String) {
        lock.lock()
        entries[sourceId] = nil
        lock.unlock()
    }

    /// Plain text of the log, for copying into a bug report.
    func text(for sourceId: String) -> String {
        entries(for: sourceId).map { e in
            var lines = ["\(e.method) \(e.url)"]
            lines.append(e.error.map { "error: \($0)" } ?? "status: \(e.status.map(String.init) ?? "?")")
            if let body = e.requestBody { lines.append("body: \(body)") }
            if let response = e.response { lines.append("response: \(response)") }
            return lines.joined(separator: "\n")
        }.joined(separator: "\n\n")
    }
}
