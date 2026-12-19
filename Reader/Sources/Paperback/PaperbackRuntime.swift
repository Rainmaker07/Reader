import CryptoKit
import Foundation
import JavaScriptCore

/// Hosts one Paperback extension bundle in its own JSContext.
/// Every JS access happens on `queue`; Swift talks to JS through JSON strings only.
final class PaperbackRuntime: @unchecked Sendable {
    let sourceId: String
    private let queue: DispatchQueue
    private var context: JSContext!
    private var calls: [Int: CheckedContinuation<String, Error>] = [:]
    private var nextCall = 1
    private let stateKey: String

    init(sourceId: String, bundle: String) throws {
        self.sourceId = sourceId
        self.stateKey = "paperback.state.\(sourceId)"
        queue = DispatchQueue(label: "paperback.\(sourceId)", qos: .userInitiated)
        var setupError: Error?
        queue.sync {
            do { try self.setUp(bundle: bundle) } catch { setupError = error }
        }
        if let setupError { throw setupError }
    }

    private func setUp(bundle: String) throws {
        guard let context = JSContext() else { throw SourceError("Could not create JavaScript context") }
        self.context = context
        context.name = "Paperback: \(sourceId)"
        var lastException: String?
        context.exceptionHandler = { _, exception in
            lastException = exception?.toString()
            if let message = lastException { print("[Paperback] exception: \(message)") }
        }

        let native = JSValue(newObjectIn: context)!
        let id = sourceId
        let log: @convention(block) (String, String) -> Void = { level, message in
            print("[\(id)] \(level): \(message)")
        }
        let timer: @convention(block) (Int, Double) -> Void = { [weak self] timerId, ms in
            self?.queue.asyncAfter(deadline: .now() + ms / 1000) {
                _ = self?.context.objectForKeyedSubscript("__pb_fireTimer")?.call(withArguments: [timerId])
            }
        }
        let fetch: @convention(block) (Int, String) -> Void = { [weak self] requestId, json in
            self?.performFetch(requestId: requestId, json: json)
        }
        let getState: @convention(block) (String) -> String? = { [weak self] key in
            self?.state[key]
        }
        let setState: @convention(block) (String, String) -> Void = { [weak self] key, value in
            guard let self else { return }
            var s = self.state
            s[key] = value.isEmpty ? nil : value
            self.state = s
        }
        let resetState: @convention(block) () -> Void = { [weak self] in self?.state = [:] }
        let userAgent: @convention(block) () -> String = { HTTP.userAgent }
        let md5: @convention(block) (String) -> String = { binary in
            let bytes = binary.unicodeScalars.map { UInt8(truncatingIfNeeded: $0.value) }
            return Insecure.MD5.hash(data: Data(bytes)).map { String(format: "%02x", $0) }.joined()
        }
        let result: @convention(block) (Int, Bool, String) -> Void = { [weak self] callId, ok, payload in
            guard let self, let continuation = self.calls.removeValue(forKey: callId) else { return }
            if ok { continuation.resume(returning: payload) } else { continuation.resume(throwing: SourceError(payload)) }
        }

        native.setObject(log, forKeyedSubscript: "log" as NSString)
        native.setObject(timer, forKeyedSubscript: "timer" as NSString)
        native.setObject(fetch, forKeyedSubscript: "fetch" as NSString)
        native.setObject(getState, forKeyedSubscript: "getState" as NSString)
        native.setObject(setState, forKeyedSubscript: "setState" as NSString)
        native.setObject(resetState, forKeyedSubscript: "resetState" as NSString)
        native.setObject(userAgent, forKeyedSubscript: "userAgent" as NSString)
        native.setObject(md5, forKeyedSubscript: "md5" as NSString)
        native.setObject(result, forKeyedSubscript: "result" as NSString)
        context.setObject(native, forKeyedSubscript: "__native" as NSString)

        for resource in ["cheerio", "paperback-shim"] {
            guard let url = Bundle.main.url(forResource: resource, withExtension: "js"),
                  let script = try? String(contentsOf: url, encoding: .utf8) else {
                throw SourceError("Missing bundled \(resource).js")
            }
            lastException = nil
            context.evaluateScript(script, withSourceURL: url)
            if let lastException { throw SourceError("\(resource).js failed: \(lastException)") }
        }

        lastException = nil
        context.evaluateScript(bundle, withSourceURL: URL(string: "paperback://\(sourceId)/index.js"))
        if let lastException { throw SourceError("Extension failed to load: \(lastException)") }
    }

    private var state: [String: String] {
        get { UserDefaults.standard.dictionary(forKey: stateKey) as? [String: String] ?? [:] }
        set { UserDefaults.standard.set(newValue, forKey: stateKey) }
    }

    // MARK: Calling into JS

    /// Calls `__pb_api[method](...args)` and returns the JSON-encoded result.
    func invoke(_ method: String, _ args: [Any?]) async throws -> Data {
        let argsData = try JSONSerialization.data(withJSONObject: args.map { $0 ?? NSNull() })
        let argsJSON = String(decoding: argsData, as: UTF8.self)
        let json: String = try await withCheckedThrowingContinuation { continuation in
            queue.async {
                let callId = self.nextCall
                self.nextCall += 1
                self.calls[callId] = continuation
                let invoke = self.context.objectForKeyedSubscript("__pb_invoke")
                _ = invoke?.call(withArguments: [callId, method, argsJSON])
            }
        }
        return Data(json.utf8)
    }

    func decode<T: Decodable>(_ type: T.Type, _ method: String, _ args: [Any?]) async throws -> T {
        let data = try await invoke(method, args)
        return try JSONDecoder().decode(T.self, from: data)
    }

    // MARK: Native fetch

    private struct FetchRequest: Decodable {
        let url: String
        let method: String
        let headers: [String: String]?
        let body: String?
        let bodyBase64: String?
    }

    private func performFetch(requestId: Int, json: String) {
        Task.detached { [weak self] in
            guard let self else { return }
            let payload: String
            var ok = true
            do {
                let req = try JSONDecoder().decode(FetchRequest.self, from: Data(json.utf8))
                guard let url = URL(string: req.url) ?? URL(string: req.url.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? "") else {
                    throw SourceError("Invalid URL: \(req.url)")
                }
                SiteMemory.note(self.sourceId, url: url)
                var request = URLRequest(url: url)
                request.httpMethod = req.method
                req.headers?.forEach { request.setValue($1, forHTTPHeaderField: $0) }
                if let body = req.body { request.httpBody = Data(body.utf8) }
                if let b64 = req.bodyBase64 { request.httpBody = Data(base64Encoded: b64) }
                let response = try await HTTP.send(request)
                RequestLog.shared.add(self.sourceId, method: req.method, url: req.url, status: response.status,
                                      body: req.body, response: response.text)
                let object: [String: Any] = [
                    "status": response.status,
                    "headers": response.headers,
                    "url": response.url?.absoluteString ?? req.url,
                    "text": response.text,
                    "base64": response.data.base64EncodedString(),
                    "mimeType": response.headers.first { $0.key.lowercased() == "content-type" }?.value ?? "",
                ]
                payload = String(decoding: try JSONSerialization.data(withJSONObject: object), as: UTF8.self)
            } catch {
                ok = false
                payload = error.localizedDescription
                RequestLog.shared.add(self.sourceId, method: "?", url: json.prefix(200).description, status: nil, body: nil,
                                      response: nil, error: error.localizedDescription)
            }
            self.queue.async {
                _ = self.context.objectForKeyedSubscript("__pb_settle")?.call(withArguments: [requestId, ok, payload])
            }
        }
    }
}
