import CryptoKit
import Foundation
import UIKit
import WebKit

/// Runs main-actor work from a background thread and waits for it.
/// WebAssembly imports are synchronous and run on a private queue, never on the main thread.
enum MainBridge {
    private final class Box<T>: @unchecked Sendable {
        var value: T
        init(_ value: T) { self.value = value }
    }

    static func run<T: Sendable>(_ fallback: T, _ body: @escaping @MainActor @Sendable () async -> T) -> T {
        precondition(!Thread.isMainThread, "MainBridge.run must not be called on the main thread")
        let box = Box(fallback)
        let semaphore = DispatchSemaphore(value: 0)
        Task { @MainActor in
            box.value = await body()
            semaphore.signal()
        }
        semaphore.wait()
        return box.value
    }
}

/// A web view without a visible UI that sources drive from WebAssembly (`js.webview_*` imports):
/// loading pages, running scripts and reading cookies.
@MainActor
final class HeadlessWebView: NSObject, WKNavigationDelegate {
    let webView: WKWebView
    private var loading = false
    private var waiters: [Int: CheckedContinuation<Void, Never>] = [:]
    private var nextWaiter = 0

    override init() {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .default()
        webView = WKWebView(frame: CGRect(x: -2000, y: 0, width: 390, height: 844), configuration: config)
        super.init()
        webView.customUserAgent = HTTP.userAgent
        webView.navigationDelegate = self
        webView.isUserInteractionEnabled = false
        // Web views that aren't in a window get their timers throttled, so park it off-screen in the app's window.
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let window = scenes.flatMap(\.windows).first { $0.isKeyWindow } ?? scenes.first?.windows.first
        window?.addSubview(webView)
    }

    deinit {
        let view = webView
        Task { @MainActor in view.removeFromSuperview() }
    }

    // MARK: Loading

    func load(_ request: URLRequest) {
        loading = true
        var request = request
        if request.value(forHTTPHeaderField: "User-Agent") == nil {
            request.setValue(HTTP.userAgent, forHTTPHeaderField: "User-Agent")
        }
        webView.load(request)
    }

    func loadHTML(_ html: String, baseURL: URL?) {
        loading = true
        webView.loadHTMLString(html, baseURL: baseURL)
    }

    /// Returns once the current navigation finishes (or after 30 seconds).
    func waitForLoad() async {
        guard loading else { return }
        await withCheckedContinuation { continuation in
            nextWaiter += 1
            let id = nextWaiter
            waiters[id] = continuation
            Task { [weak self] in
                try? await Task.sleep(for: .seconds(30))
                // Only if this wait is still going: an old time limit must not cut a later page short.
                guard let self, self.waiters[id] != nil else { return }
                self.finishLoading()
            }
        }
    }

    private func finishLoading() {
        loading = false
        let pending = waiters
        waiters = [:]
        pending.values.forEach { $0.resume() }
    }

    nonisolated func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        Task { @MainActor in self.finishLoading() }
    }

    nonisolated func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        Task { @MainActor in self.finishLoading() }
    }

    nonisolated func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        Task { @MainActor in self.finishLoading() }
    }

    /// The page's process was ended (usually for memory): it will never report that it finished.
    nonisolated func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        Task { @MainActor in self.finishLoading() }
    }

    // MARK: Scripts

    private static func text(_ value: Any?) -> String? {
        switch value {
        case nil, is NSNull: return nil
        case let s as String: return s
        case let n as NSNumber: return n.stringValue
        case let object?:
            guard JSONSerialization.isValidJSONObject(object),
                  let data = try? JSONSerialization.data(withJSONObject: object) else { return "\(object)" }
            return String(decoding: data, as: UTF8.self)
        }
    }

    func evaluate(_ script: String) async -> String? {
        await withCheckedContinuation { continuation in
            webView.evaluateJavaScript(script) { result, error in
                continuation.resume(returning: error == nil ? Self.text(result) : nil)
            }
        }
    }

    /// Runs `script` as the body of an async function, so it may use `await` and `return`.
    func evaluateAsync(_ script: String) async -> String? {
        let wrapped = script.contains("return") ? script : "return (\(script))"
        for body in [wrapped, script] {
            let result: String?? = await withCheckedContinuation { continuation in
                webView.callAsyncJavaScript(body, arguments: [:], in: nil, in: .page) { outcome in
                    switch outcome {
                    case .success(let value): continuation.resume(returning: .some(Self.text(value)))
                    case .failure: continuation.resume(returning: .none)
                    }
                }
            }
            if let result { return result }
        }
        return nil
    }

    func addUserScript(_ source: String, atDocumentEnd: Bool, mainFrameOnly: Bool) {
        let script = WKUserScript(source: source, injectionTime: atDocumentEnd ? .atDocumentEnd : .atDocumentStart,
                                  forMainFrameOnly: mainFrameOnly)
        webView.configuration.userContentController.addUserScript(script)
    }

    /// Compiles a content blocker rule list (JSON) and applies it to this web view.
    func setRuleList(_ json: String) async -> Bool {
        // Compiled lists stay on disk, so the same rules always use the same name.
        let name = "rules-" + SHA256.hash(data: Data(json.utf8)).prefix(12).map { String(format: "%02x", $0) }.joined()
        Self.removeOldRuleLists()
        return await withCheckedContinuation { continuation in
            WKContentRuleListStore.default().compileContentRuleList(forIdentifier: name, encodedContentRuleList: json) { list, _ in
                guard let list else { continuation.resume(returning: false); return }
                Task { @MainActor in
                    self.webView.configuration.userContentController.add(list)
                    continuation.resume(returning: true)
                }
            }
        }
    }

    private static var cleaned = false

    /// Versions before 0.7.0 left one list behind for every web view a source opened.
    private static func removeOldRuleLists() {
        guard !cleaned, let store = WKContentRuleListStore.default() else { return }
        cleaned = true
        store.getAvailableContentRuleListIdentifiers { names in
            for name in names ?? [] where name.hasPrefix("reader-") {
                store.removeContentRuleList(forIdentifier: name) { _ in }
            }
        }
    }

    // MARK: Cookies

    func cookies() async -> [HTTPCookie] {
        await webView.configuration.websiteDataStore.httpCookieStore.allCookies()
    }

    /// Deletes cookies matching the given name, value and domain; with `all` it deletes every cookie.
    func deleteCookies(all: Bool, name: String, value: String, domain: String) async {
        let store = webView.configuration.websiteDataStore.httpCookieStore
        for cookie in await store.allCookies() {
            if all || (cookie.name == name && (value.isEmpty || cookie.value == value) && (domain.isEmpty || cookie.domain.hasSuffix(domain))) {
                await store.deleteCookie(cookie)
                HTTPCookieStorage.shared.deleteCookie(cookie)
            }
        }
    }
}
