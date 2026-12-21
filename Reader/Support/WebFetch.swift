import Foundation
import WebKit

/// Sends a request from inside a real web view of the site itself.
///
/// Some Cloudflare setups accept the check in a browser but still refuse the same cookie from a plain
/// URLSession request (they look at more than the cookie). For such a host, once a retry after passing the check
/// is still refused, requests to it are made with `fetch()` from a page of that site instead, which is the browser
/// itself talking to the site. It handles text and binary answers, cookies and redirects like any page would.
@MainActor
final class WebFetch {
    static let shared = WebFetch()

    /// Hosts whose requests go through a web view. Checked for every request, so it can be read from any thread
    /// without waiting for the main one.
    private final class Hosts: @unchecked Sendable {
        private let lock = NSLock()
        private var names: Set<String> = []
        func contains(_ host: String) -> Bool { lock.withLock { names.contains(host) } }
        func insert(_ host: String) -> Bool { lock.withLock { names.insert(host).inserted } }
        func remove(_ host: String) { lock.withLock { _ = names.remove(host) } }
    }

    nonisolated private static let hosts = Hosts()
    private var views: [String: HeadlessWebView] = [:]
    private var preparing: [String: Task<HeadlessWebView?, Never>] = [:]

    nonisolated static func handles(_ host: String) -> Bool { hosts.contains(host) }

    /// Starts sending this host's requests through the web view. Returns false if it already was.
    func adopt(_ host: String) -> Bool { Self.hosts.insert(host) }

    func stop(_ host: String) {
        Self.hosts.remove(host)
        views[host] = nil
    }

    /// A web view sitting on a normal page of the site (not a check page), ready to run `fetch`.
    private func view(for host: String, origin: URL) async -> HeadlessWebView? {
        if let existing = views[host] { return existing }
        if let task = preparing[host] { return await task.value }
        let task = Task { () -> HeadlessWebView? in
            let view = HeadlessWebView()
            var home = URLComponents()
            home.scheme = origin.scheme
            home.host = origin.host()
            home.port = origin.port
            home.path = "/"
            guard let url = home.url else { return nil }
            let store = WKWebsiteDataStore.default().httpCookieStore
            for cookie in HTTPCookieStorage.shared.cookies(for: url) ?? [] { await store.setCookie(cookie) }
            view.load(URLRequest(url: url))
            await view.waitForLoad()
            let script = "(document.title + ' ' + (document.body ? document.body.innerText.slice(0, 800) : '')).toLowerCase()"
            let deadline = Date().addingTimeInterval(15)
            while Date() < deadline {
                if let text = await view.evaluate(script), !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                   !Cloudflare.looksLikeChallenge(text) {
                    return view
                }
                try? await Task.sleep(for: .milliseconds(600))
            }
            return nil
        }
        preparing[host] = task
        let view = await task.value
        preparing[host] = nil
        if let view { views[host] = view }
        return view
    }

    private static let forbidden: Set<String> = [
        "user-agent", "cookie", "host", "referer", "origin", "accept-encoding", "content-length", "connection",
    ]

    /// Makes the request from the page. Returns nil when that isn't possible, so the caller can fall back.
    func fetch(_ request: URLRequest) async -> HTTP.Response? {
        guard let url = request.url, let host = url.host()?.lowercased(), ["http", "https"].contains(url.scheme ?? ""),
              let view = await view(for: host, origin: url) else { return nil }
        var headers: [String: String] = [:]
        for (key, value) in request.allHTTPHeaderFields ?? [:] where !Self.forbidden.contains(key.lowercased()) {
            headers[key] = value
        }
        let method = (request.httpMethod ?? "GET").uppercased()
        let body: Any = request.httpBody.flatMap { String(data: $0, encoding: .utf8) } ?? NSNull()
        let script = """
        const opts = { method: method, headers: headers, credentials: 'include', redirect: 'follow' };
        if (body !== null && method !== 'GET' && method !== 'HEAD') opts.body = body;
        const r = await fetch(url, opts);
        const buf = new Uint8Array(await r.arrayBuffer());
        let bin = '';
        for (let i = 0; i < buf.length; i += 0x8000) { bin += String.fromCharCode.apply(null, buf.subarray(i, i + 0x8000)); }
        const h = {};
        r.headers.forEach((v, k) => { h[k] = v; });
        return JSON.stringify({ status: r.status, url: r.url, headers: h, body: btoa(bin) });
        """
        let arguments: [String: Any] = ["url": url.absoluteString, "method": method, "headers": headers, "body": body]
        let output: String? = await withCheckedContinuation { continuation in
            view.webView.callAsyncJavaScript(script, arguments: arguments, in: nil, in: .page) { outcome in
                switch outcome {
                case .success(let value): continuation.resume(returning: value as? String)
                case .failure: continuation.resume(returning: nil)
                }
            }
        }
        guard let output, let json = try? JSONSerialization.jsonObject(with: Data(output.utf8)) as? [String: Any],
              let status = json["status"] as? Int else {
            // The page is probably gone or sent back to a check; start over next time.
            views[host] = nil
            return nil
        }
        let headerPairs = (json["headers"] as? [String: String]) ?? [:]
        let data = (json["body"] as? String).flatMap { Data(base64Encoded: $0) } ?? Data()
        return HTTP.Response(status: status, headers: headerPairs, url: (json["url"] as? String).flatMap(URL.init(string:)) ?? url, data: data)
    }
}
