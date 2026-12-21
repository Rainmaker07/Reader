import SwiftUI
import UIKit
import WebKit

/// Detects Cloudflare challenge pages and lets the user pass them in a web view.
///
/// Every source runtime goes through `HTTP.send`. When a response is a challenge, the request waits while a
/// web view (sharing the app's User-Agent) loads the page. Once Cloudflare sets `cf_clearance`, the web view's
/// cookies are copied into `HTTPCookieStorage.shared` and the original request is sent again.
enum Cloudflare {
    /// Phrases that appear on bot-check pages (lowercased).
    static let challengePhrases = [
        "just a moment", "checking your browser", "verify you are human", "verifying you are human",
        "attention required", "captcha", "security check", "ddos-guard", "performing security verification",
        "enable javascript and cookies to continue", "checking if the site connection is secure",
    ]

    /// Whether page text (any case) looks like a bot-check page.
    static func looksLikeChallenge(_ text: String) -> Bool {
        let lowered = text.lowercased()
        return challengePhrases.contains { lowered.contains($0) }
    }

    static func isChallenge(_ response: HTTP.Response) -> Bool {
        guard [403, 429, 503].contains(response.status) else { return false }
        let headers = Dictionary(response.headers.map { ($0.key.lowercased(), $0.value.lowercased()) },
                                 uniquingKeysWith: { first, _ in first })
        if headers["cf-mitigated"] == "challenge" { return true }
        let body = String(decoding: response.data.prefix(256 * 1024), as: UTF8.self)
        if headers["server"]?.contains("cloudflare") == true,
           body.contains("challenge-platform") || body.contains("cf_chl_")
            || body.contains("cf-browser-verification") || body.contains("<title>Just a moment") {
            return true
        }
        // Other firewalls: a small HTML page that talks about a check instead of data.
        let type = headers["content-type"] ?? ""
        return response.data.count < 128 * 1024 && (type.contains("html") || type.isEmpty) && looksLikeChallenge(body)
    }

    /// A definite Cloudflare check (not just any refusal): used where a plain "Forbidden" is common, such as images.
    static func isStrongChallenge(_ response: HTTP.Response) -> Bool {
        guard [403, 429, 503].contains(response.status) else { return false }
        if response.headers.contains(where: { $0.key.lowercased() == "cf-mitigated" && $0.value.lowercased() == "challenge" }) { return true }
        let body = String(decoding: response.data.prefix(64 * 1024), as: UTF8.self)
        return body.contains("<title>Just a moment") || body.contains("challenge-platform") || body.contains("cf_chl_")
    }

    /// The `cf_clearance` cookie stored for a host, if any.
    static func clearance(for url: URL) -> HTTPCookie? {
        HTTPCookieStorage.shared.cookies(for: url)?.first { $0.name == "cf_clearance" }
    }

    static func matches(_ cookie: HTTPCookie, host: String) -> Bool {
        var domain = cookie.domain.lowercased()
        if domain.hasPrefix(".") { domain.removeFirst() }
        return host == domain || host.hasSuffix("." + domain)
    }

    /// Copies every web view cookie into the store URLSession uses.
    @MainActor
    static func syncCookiesFromWebView() async {
        let cookies = await WKWebsiteDataStore.default().httpCookieStore.allCookies()
        for cookie in cookies { HTTPCookieStorage.shared.setCookie(cookie) }
    }

    /// Removes the cookies that apply to one site from both stores.
    @MainActor
    static func clearCookies(for url: URL) async {
        guard let host = url.host else { return }
        for cookie in HTTPCookieStorage.shared.cookies ?? [] where matches(cookie, host: host) {
            HTTPCookieStorage.shared.deleteCookie(cookie)
        }
        let store = WKWebsiteDataStore.default().httpCookieStore
        for cookie in await store.allCookies() where matches(cookie, host: host) {
            await store.deleteCookie(cookie)
        }
    }

    /// Removes cookies from both the URLSession store and the web view store.
    @MainActor
    static func clearAllCookies() async {
        HTTPCookieStorage.shared.removeCookies(since: .distantPast)
        let store = WKWebsiteDataStore.default()
        let records = await store.dataRecords(ofTypes: WKWebsiteDataStore.allWebsiteDataTypes())
        await store.removeData(ofTypes: WKWebsiteDataStore.allWebsiteDataTypes(), for: records)
    }
}

/// Presents one challenge at a time in a window above everything else (so it also works over the reader).
@MainActor
final class CloudflareSolver {
    static let shared = CloudflareSolver()

    struct Challenge: Identifiable {
        let id = UUID()
        let url: URL
        let host: String
        /// Automatic challenges close themselves once `cf_clearance` arrives; manual ones wait for Done.
        let automatic: Bool
        var waitsForUser: Bool { !automatic }
    }

    private var current: Challenge?
    private var pending: [Challenge] = []
    private var waiters: [String: [CheckedContinuation<Bool, Never>]] = [:]
    private var declined: [String: Date] = [:]
    private var window: UIWindow?
    /// Hosts where a silent attempt failed (or didn't help) recently: go straight to the visible page.
    private var silentFailed: [String: Date] = [:]

    /// Tries to pass a check without showing anything: loads the site in a hidden web view and waits for the
    /// check page to turn into the real page. Automatic checks (JavaScript, "verifying…") usually clear; checks
    /// that need a tap don't, and those fall back to the visible page.
    private func silentSolve(url: URL, host: String) async -> Bool {
        if let failed = silentFailed[host], Date().timeIntervalSince(failed) < 600 { return false }
        guard UIApplication.shared.applicationState == .active else { return false }
        let view = HeadlessWebView()
        let store = WKWebsiteDataStore.default().httpCookieStore
        for cookie in HTTPCookieStorage.shared.cookies(for: url) ?? [] { await store.setCookie(cookie) }
        view.load(URLRequest(url: url))
        let script = "(document.title + ' ' + (document.body ? document.body.innerText.slice(0, 800) : '')).toLowerCase()"
        let deadline = Date().addingTimeInterval(14)
        var passed = false
        while Date() < deadline {
            try? await Task.sleep(for: .milliseconds(700))
            guard let text = await view.evaluate(script),
                  !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
            if !Cloudflare.looksLikeChallenge(text) { passed = true; break }
        }
        view.webView.stopLoading()
        guard passed else {
            silentFailed[host] = Date()
            return false
        }
        // Let the page finish setting its cookies, then hand them to URLSession.
        try? await Task.sleep(for: .milliseconds(500))
        await Cloudflare.syncCookiesFromWebView()
        return true
    }

    /// Called when a retry after a silent pass still met the check, so the next one shows the page.
    func silentDidNotHelp(host: String) { silentFailed[host] = Date() }

    /// Shows the challenge for `url` and returns whether it was passed. Concurrent calls for the same host share one web view.
    func solve(url: URL) async -> Bool {
        guard let host = url.host()?.lowercased() else { return false }
        // After a cancel, don't pop the sheet again for every image on the page.
        if let date = declined[host], Date().timeIntervalSince(date) < 120 { return false }
        // Nobody is there to pass a check during a background refresh; waiting would only hang it.
        guard UIApplication.shared.applicationState != .background else { return false }
        return await withCheckedContinuation { continuation in
            let isFirst = waiters[host] == nil
            waiters[host, default: []].append(continuation)
            if isFirst {
                let challenge = Challenge(url: url, host: host, automatic: true)
                Task {
                    if await silentSolve(url: url, host: host) { complete(challenge, solved: true) } else { enqueue(challenge) }
                }
            }
        }
    }

    /// Opens `url` and waits until the user taps Done or Cancel. Used when a source asks for a bypass itself.
    func solveManually(url: URL) async -> Bool {
        guard let host = url.host()?.lowercased() else { return false }
        // Details and chapters load together and fail together: don't ask again right after a cancel.
        if let date = declined[host], Date().timeIntervalSince(date) < 15 { return false }
        guard UIApplication.shared.applicationState != .background else { return false }
        return await withCheckedContinuation { continuation in
            let isFirst = waiters[host] == nil
            waiters[host, default: []].append(continuation)
            // A check for this site is already open or under way: share its result instead of queueing a second page.
            guard isFirst else { return }
            let challenge = Challenge(url: url, host: host, automatic: false)
            Task {
                if await silentSolve(url: url, host: host) { complete(challenge, solved: true) } else { enqueue(challenge) }
            }
        }
    }

    /// Opens a site so the user can log in or pass a check by hand.
    func open(_ url: URL) {
        guard let host = url.host()?.lowercased() else { return }
        enqueue(Challenge(url: url, host: host, automatic: false))
    }

    private func enqueue(_ challenge: Challenge) {
        if current == nil { present(challenge) } else { pending.append(challenge) }
    }

    private func present(_ challenge: Challenge) {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        guard let scene = scenes.first(where: { $0.activationState == .foregroundActive }) ?? scenes.first else {
            complete(challenge, solved: false)
            return
        }
        current = challenge
        let window = UIWindow(windowScene: scene)
        window.windowLevel = .alert + 1
        let root = UIViewController()
        root.view.backgroundColor = .clear
        window.rootViewController = root
        window.makeKeyAndVisible()
        self.window = window

        let view = CloudflareView(challenge: challenge) { [weak self] solved in
            self?.finish(challenge, solved: solved)
        }
        let host = UIHostingController(rootView: view)
        host.isModalInPresentation = true
        root.present(host, animated: true)
    }

    private func finish(_ challenge: Challenge, solved: Bool) {
        guard current?.id == challenge.id else { return }
        Task {
            if solved { await Cloudflare.syncCookiesFromWebView() }
            complete(challenge, solved: solved)
            let window = self.window
            window?.rootViewController?.dismiss(animated: true) {
                window?.isHidden = true
            }
            self.window = nil
            current = nil
            try? await Task.sleep(for: .milliseconds(450))
            if current == nil, !pending.isEmpty { present(pending.removeFirst()) }
        }
    }

    private func complete(_ challenge: Challenge, solved: Bool) {
        let waiting = waiters.removeValue(forKey: challenge.host) ?? []
        if solved {
            declined[challenge.host] = nil
        } else if challenge.automatic || !waiting.isEmpty {
            // Closing a site you opened yourself isn't a refusal; cancelling a check that something waits for is.
            declined[challenge.host] = Date()
        }
        for waiter in waiting {
            waiter.resume(returning: solved)
        }
    }
}

// MARK: - UI

struct CloudflareView: View {
    let challenge: CloudflareSolver.Challenge
    let onFinish: (Bool) -> Void
    @State private var loading = true
    @State private var reloadToken = 0

    var body: some View {
        NavigationStack {
            ChallengeWebView(challenge: challenge, reloadToken: reloadToken, loading: $loading) { onFinish(true) }
                .ignoresSafeArea(edges: .bottom)
                .safeAreaInset(edge: .top) {
                    if challenge.waitsForUser {
                        Label("Pass the check or log in, then tap Done.", systemImage: "checkmark.shield")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 16).padding(.vertical, 10)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .glassEffect(.regular, in: .rect(cornerRadius: 18))
                            .padding(.horizontal, 12).padding(.top, 4)
                    } else {
                        Label("Complete the check if one appears. This closes by itself once the site lets you in.",
                              systemImage: "checkmark.shield")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 16).padding(.vertical, 10)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .glassEffect(.regular, in: .rect(cornerRadius: 18))
                            .padding(.horizontal, 12).padding(.top, 4)
                    }
                }
                .navigationTitle(challenge.host)
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Cancel", systemImage: "xmark") { onFinish(false) }
                    }
                    ToolbarItem(placement: .principal) {
                        HStack(spacing: 6) {
                            if loading { ProgressView().controlSize(.small) }
                            Text(challenge.host).font(.headline).lineLimit(1)
                        }
                    }
                    ToolbarItemGroup(placement: .confirmationAction) {
                        Button("Reload", systemImage: "arrow.clockwise") { reloadToken += 1 }
                        Button("Done", systemImage: "checkmark") { onFinish(true) }
                            .buttonStyle(.glassProminent)
                    }
                }
        }
    }
}

struct ChallengeWebView: UIViewRepresentable {
    let challenge: CloudflareSolver.Challenge
    let reloadToken: Int
    @Binding var loading: Bool
    let onSolved: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .default()
        let webView = WKWebView(frame: .zero, configuration: config)
        // cf_clearance is bound to the User-Agent, so the web view must look exactly like our URLSession requests.
        webView.customUserAgent = HTTP.userAgent
        webView.allowsBackForwardNavigationGestures = true
        webView.navigationDelegate = context.coordinator
        context.coordinator.webView = webView
        context.coordinator.start()
        return webView
    }

    func updateUIView(_ webView: WKWebView, context: Context) {
        context.coordinator.parent = self
        if context.coordinator.reloadToken != reloadToken {
            context.coordinator.reloadToken = reloadToken
            webView.reload()
        }
    }

    static func dismantleUIView(_ webView: WKWebView, coordinator: Coordinator) {
        coordinator.stop()
    }

    @MainActor
    final class Coordinator: NSObject, WKNavigationDelegate, WKHTTPCookieStoreObserver {
        var parent: ChallengeWebView
        weak var webView: WKWebView?
        var reloadToken = 0
        private var initialClearance: String?
        private var done = false
        private var observing = false

        init(_ parent: ChallengeWebView) {
            self.parent = parent
            self.reloadToken = parent.reloadToken
        }

        private var store: WKHTTPCookieStore { WKWebsiteDataStore.default().httpCookieStore }

        func start() {
            Task {
                // Hand the web view any cookies URLSession already has (logins, previous clearances).
                for cookie in HTTPCookieStorage.shared.cookies(for: parent.challenge.url) ?? [] {
                    await store.setCookie(cookie)
                }
                initialClearance = await clearance()?.value
                store.add(self)
                observing = true
                var request = URLRequest(url: parent.challenge.url)
                request.setValue(HTTP.userAgent, forHTTPHeaderField: "User-Agent")
                webView?.load(request)
            }
        }

        func stop() {
            if observing { store.remove(self); observing = false }
        }

        private func clearance() async -> HTTPCookie? {
            let host = parent.challenge.host
            return await store.allCookies().first { $0.name == "cf_clearance" && Cloudflare.matches($0, host: host) }
        }

        /// Automatic challenges finish when a new clearance appears, or when a page that isn't a challenge
        /// loads while a clearance exists (the web view already had one URLSession lacked).
        private func check(pageLoaded: Bool) {
            guard parent.challenge.automatic, !done else { return }
            Task {
                guard let cookie = await clearance() else { return }
                var passed = cookie.value != initialClearance
                if !passed, pageLoaded, let webView {
                    let title = (try? await webView.evaluateJavaScript("document.title") as? String) ?? ""
                    let lowered = title.lowercased()
                    passed = !lowered.contains("just a moment") && !lowered.contains("attention required")
                        && !lowered.contains("verify") && !title.isEmpty
                }
                guard passed, !done else { return }
                done = true
                // Give the page a beat to set any companion cookies before we copy them.
                try? await Task.sleep(for: .milliseconds(600))
                parent.onSolved()
            }
        }

        nonisolated func cookiesDidChange(in cookieStore: WKHTTPCookieStore) {
            Task { @MainActor in self.check(pageLoaded: false) }
        }

        func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
            parent.loading = true
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            parent.loading = false
            check(pageLoaded: true)
        }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            parent.loading = false
        }

        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            parent.loading = false
        }
    }
}
