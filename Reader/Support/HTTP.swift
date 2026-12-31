import Foundation
import WebKit

/// Shared networking for every source runtime. Cookies are shared with web views via HTTPCookieStorage.
enum HTTP {
    /// The User-Agent every request and every web view uses. `cf_clearance` cookies only work for the exact
    /// User-Agent that earned them, and Cloudflare also compares it with what the browser really is. So it is
    /// read from WebKit itself (`detectUserAgent`) instead of being built by hand; the built string below is
    /// only a fallback until that has run.
    static var userAgent: String { agent.value }

    private final class Agent: @unchecked Sendable {
        private let lock = NSLock()
        private var stored = UserDefaults.standard.string(forKey: "http.webkitUserAgent") ?? HTTP.builtUserAgent
        var value: String {
            lock.lock()
            defer { lock.unlock() }
            return stored
        }
        func set(_ new: String) {
            lock.lock()
            stored = new
            lock.unlock()
        }
    }

    private static let agent = Agent()

    private static let builtUserAgent: String = {
        let v = ProcessInfo.processInfo.operatingSystemVersion
        let os = "\(v.majorVersion)_\(v.minorVersion)" + (v.patchVersion > 0 ? "_\(v.patchVersion)" : "")
        return "Mozilla/5.0 (iPhone; CPU iPhone OS \(os) like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) "
            + "Version/\(v.majorVersion).\(v.minorVersion) Mobile/15E148 Safari/604.1"
    }()

    /// Asks a web view for Safari's real User-Agent. Call once at launch, on the main thread.
    @MainActor
    static func detectUserAgent() {
        // It only changes with iOS itself, and starting a web view slows the launch down, so ask once per iOS version.
        let system = ProcessInfo.processInfo.operatingSystemVersionString
        let defaults = UserDefaults.standard
        if defaults.string(forKey: "http.webkitUserAgent.system") == system, defaults.string(forKey: "http.webkitUserAgent") != nil { return }
        let view = WKWebView(frame: .zero)
        guard let real = view.value(forKey: "userAgent") as? String, real.hasPrefix("Mozilla/") else { return }
        agent.set(real)
        defaults.set(real, forKey: "http.webkitUserAgent")
        defaults.set(system, forKey: "http.webkitUserAgent.system")
    }

    /// Set this header (any value) on a request to skip the Cloudflare web view for it. It is not sent.
    static let noChallengeHeader = "X-Reader-No-Challenge"

    static let session: URLSession = {
        let config = URLSessionConfiguration.default
        config.httpCookieStorage = .shared
        config.httpShouldSetCookies = true
        config.requestCachePolicy = .useProtocolCachePolicy
        config.urlCache = URLCache(memoryCapacity: 32 << 20, diskCapacity: 512 << 20)
        config.timeoutIntervalForRequest = 30
        return URLSession(configuration: config)
    }()

    struct Response: Sendable {
        var status: Int
        var headers: [String: String]
        var url: URL?
        var data: Data

        var text: String {
            String(data: data, encoding: .utf8) ?? String(decoding: data, as: UTF8.self)
        }
    }

    /// Sends a request, politely. Requests wait their turn per host (see `RateLimiter`), a `429` answer pauses
    /// the host and retries, and a Cloudflare challenge opens a web view whose result is used for one more try.
    /// `minInterval` is the pace a source asked for. `image` requests use a wider pool and aren't spaced out.
    static func send(_ request: URLRequest, minInterval: TimeInterval? = nil, image: Bool = false) async throws -> Response {
        var request = request
        let interactive = request.value(forHTTPHeaderField: noChallengeHeader) == nil
        request.setValue(nil, forHTTPHeaderField: noChallengeHeader)

        var response = try await throttled(request, minInterval: minInterval, image: image)
        var attempt = 0
        while attempt < 2, isRateLimited(response) {
            let wait = RateLimiter.retryAfter(response.headers) ?? Double(2 << attempt)
            if let host = request.url?.host()?.lowercased() { await RateLimiter.shared.penalize(host, seconds: wait) }
            try await Task.sleep(for: .seconds(min(max(wait, 1), 30)))
            attempt += 1
            response = try await throttled(request, minInterval: minInterval, image: image)
        }

        // A page that sets a cookie with JavaScript before the site gives real answers: run it once, then retry.
        if interactive, let url = request.url, !image, JSChallenge.needed(for: response, url: url), await JSChallenge.shared.pass(url: url) {
            response = try await throttled(request, minInterval: minInterval, image: image)
        }

        // Image servers often refuse a request that doesn't say which page it comes from.
        if image, response.status == 403, request.value(forHTTPHeaderField: "Referer") == nil,
           let referer = refererRoot(for: request.url) {
            var withReferer = request
            withReferer.setValue(referer, forHTTPHeaderField: "Referer")
            let retry = try await throttled(withReferer, minInterval: minInterval, image: image)
            if (200..<400).contains(retry.status) { return retry }
        }

        // A plain "Forbidden" for an image isn't a bot check; only open the check page for a real one.
        let blocked = image ? Cloudflare.isStrongChallenge(response) : Cloudflare.isChallenge(response)
        guard interactive, blocked, let url = request.url else { return response }
        guard await CloudflareSolver.shared.solve(url: url) else { return response }
        var retried = try await throttled(request, minInterval: minInterval, image: image)
        if Cloudflare.isChallenge(retried), let host = url.host()?.lowercased() {
            // The check was passed but URLSession is still refused: let the site's own page make the requests.
            if await WebFetch.shared.adopt(host) {
                retried = try await throttled(request, minInterval: minInterval, image: image)
            }
            if Cloudflare.isChallenge(retried) {
                await WebFetch.shared.stop(host)
                await CloudflareSolver.shared.silentDidNotHelp(host: host)
            }
        }
        return retried
    }

    /// `https://example.com/` for `https://cdn.example.com/a.jpg`: the site an image belongs to.
    static func refererRoot(for url: URL?) -> String? {
        guard let url, let scheme = url.scheme, let host = url.host()?.lowercased() else { return nil }
        var labels = host.split(separator: ".").map(String.init)
        // "example.co.uk" is already the site itself.
        if labels.count > 2, host != TelemetryRules.registrable(host) { labels.removeFirst() }
        return "\(scheme)://\(labels.joined(separator: "."))/"
    }

    private static func isRateLimited(_ response: Response) -> Bool {
        response.status == 429
            || (response.status == 503 && RateLimiter.retryAfter(response.headers) != nil)
    }

    private static func throttled(_ request: URLRequest, minInterval: TimeInterval?, image: Bool) async throws -> Response {
        guard let host = request.url?.host()?.lowercased() else { return try await perform(request) }
        let counted = await RateLimiter.shared.acquire(host, minInterval: minInterval, image: image)
        do {
            // It may have been given up while waiting for its turn.
            try Task.checkCancellation()
            let response = try await perform(request)
            if counted { await RateLimiter.shared.release(host, image: image) }
            return response
        } catch {
            if counted { await RateLimiter.shared.release(host, image: image) }
            throw error
        }
    }

    private static func perform(_ request: URLRequest) async throws -> Response {
        if let host = request.url?.host()?.lowercased(), WebFetch.handles(host),
           let response = await WebFetch.shared.fetch(request) {
            return response
        }
        var request = request
        let clearance = request.url.flatMap { Cloudflare.clearance(for: $0) }
        if let clearance {
            // A clearance only counts with the User-Agent that earned it, so it wins over a source's own.
            request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
            // URLSession doesn't add stored cookies when a source sets its own Cookie header.
            if let cookie = request.value(forHTTPHeaderField: "Cookie"), !cookie.contains("cf_clearance=") {
                request.setValue(cookie + "; cf_clearance=\(clearance.value)", forHTTPHeaderField: "Cookie")
            }
        } else if request.value(forHTTPHeaderField: "User-Agent") == nil {
            request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        }
        // Cloudflare's bot checks look at the whole header set, and URLSession sends very few headers on its own.
        if request.value(forHTTPHeaderField: "Accept-Language") == nil {
            request.setValue(Locale.preferredLanguages.prefix(3).joined(separator: ", "), forHTTPHeaderField: "Accept-Language")
        }
        if request.value(forHTTPHeaderField: "Accept") == nil, request.httpMethod ?? "GET" == "GET", clearance != nil {
            request.setValue("text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8", forHTTPHeaderField: "Accept")
        }
        let (data, response) = try await session.data(for: request)
        let http = response as? HTTPURLResponse
        var headers: [String: String] = [:]
        for (k, v) in http?.allHeaderFields ?? [:] {
            headers[String(describing: k)] = String(describing: v)
        }
        return Response(status: http?.statusCode ?? 0, headers: headers, url: response.url, data: data)
    }

    /// Blocking variant used by the WebAssembly runtime, whose imports are synchronous.
    /// Never call this from the main thread.
    static func sendBlocking(_ request: URLRequest) -> Result<Response, Error> {
        let semaphore = DispatchSemaphore(value: 0)
        let box = ResultBox()
        Task.detached {
            do { box.value = .success(try await send(request)) } catch { box.value = .failure(error) }
            semaphore.signal()
        }
        semaphore.wait()
        return box.value
    }

    private final class ResultBox: @unchecked Sendable {
        var value: Result<Response, Error> = .failure(SourceError("No response"))
    }

    static func getJSON<T: Decodable>(_ type: T.Type, from url: URL, headers: [String: String] = [:]) async throws -> T {
        var request = URLRequest(url: url)
        headers.forEach { request.setValue($1, forHTTPHeaderField: $0) }
        let response = try await send(request)
        guard (200..<300).contains(response.status) else {
            throw SourceError("HTTP \(response.status) for \(url.host() ?? url.absoluteString)")
        }
        return try JSONDecoder().decode(T.self, from: response.data)
    }
}
