import Foundation
import UIKit
import WebKit

/// Sites that hand out a cookie only to clients that run JavaScript (a script in the page sets, for example,
/// `mpo_jsok`, and until that cookie exists the site answers with odd 404, 410 or 403 pages).
///
/// When a page carries such a script and no matching cookie is stored yet, the page is opened in a hidden web
/// view so its script runs, the cookies it sets are copied into the store URLSession uses, and the request is
/// sent again.
@MainActor
final class JSChallenge {
    static let shared = JSChallenge()

    private var lastTry: [String: Date] = [:]
    private var running: [String: Task<Bool, Never>] = [:]
    nonisolated private static let marker = Data("js-challenge".utf8)

    /// Whether a response is a page with such a script and the cookie is still missing.
    nonisolated static func needed(for response: HTTP.Response, url: URL) -> Bool {
        let type = response.headers.first { $0.key.lowercased() == "content-type" }?.value.lowercased() ?? ""
        guard type.contains("html") || type.isEmpty, response.data.count < 2_000_000 else { return false }
        // Every page is checked, so search the bytes instead of building a string from them.
        guard response.data.prefix(64 * 1024).range(of: marker) != nil else { return false }
        return !hasCookie(for: url)
    }

    nonisolated static func hasCookie(for url: URL) -> Bool {
        (HTTPCookieStorage.shared.cookies(for: url) ?? []).contains { $0.name.lowercased().contains("jsok") }
    }

    /// Opens the page, waits for the script's cookie, and returns whether it appeared.
    func pass(url: URL) async -> Bool {
        guard let host = url.host()?.lowercased() else { return false }
        // Requests made while the script is still running wait for the same result.
        if let task = running[host] { return await task.value }
        let task = Task { await attempt(url: url, host: host) }
        running[host] = task
        defer { running[host] = nil }
        return await task.value
    }

    private func attempt(url: URL, host: String) async -> Bool {
        if let last = lastTry[host], Date().timeIntervalSince(last) < 45 { return Self.hasCookie(for: url) }
        guard UIApplication.shared.applicationState == .active else { return false }
        lastTry[host] = Date()
        let view = HeadlessWebView()
        let store = WKWebsiteDataStore.default().httpCookieStore
        for cookie in HTTPCookieStorage.shared.cookies(for: url) ?? [] { await store.setCookie(cookie) }
        view.load(URLRequest(url: url))
        await view.waitForLoad()
        var found = false
        let deadline = Date().addingTimeInterval(12)
        while Date() < deadline {
            if await store.allCookies().contains(where: { $0.name.lowercased().contains("jsok") && Cloudflare.matches($0, host: host) }) {
                found = true
                break
            }
            try? await Task.sleep(for: .milliseconds(500))
        }
        view.webView.stopLoading()
        guard found else { return false }
        await Cloudflare.syncCookiesFromWebView()
        return true
    }
}
