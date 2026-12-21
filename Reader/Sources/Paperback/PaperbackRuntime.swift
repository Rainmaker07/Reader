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
        self.stateKey = Self.stateKey(sourceId)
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
            let new = value.isEmpty ? nil : value
            guard self.state[key] != new else { return }
            self.state[key] = new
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

        let utf8: @convention(block) (JSValue, Int, Int) -> String = { Self.text(in: $0, offset: $1, length: $2) }
        // Binary strings hold one byte per character, which is what Latin-1 is.
        let atob: @convention(block) (String) -> String? = { text in
            let padded = text + String(repeating: "=", count: (4 - text.utf8.count % 4) % 4)
            return Data(base64Encoded: padded).flatMap { String(data: $0, encoding: .isoLatin1) }
        }
        let btoa: @convention(block) (String) -> String? = { $0.data(using: .isoLatin1)?.base64EncodedString() }

        native.setObject(utf8, forKeyedSubscript: "utf8" as NSString)
        native.setObject(atob, forKeyedSubscript: "atob" as NSString)
        native.setObject(btoa, forKeyedSubscript: "btoa" as NSString)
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

    /// The extension's saved values. Kept in memory because extensions read them several times per request;
    /// only touched on `queue`.
    private lazy var state: [String: String] = UserDefaults.standard.dictionary(forKey: stateKey) as? [String: String] ?? [:] {
        didSet { UserDefaults.standard.set(state, forKey: stateKey) }
    }

    /// Where an extension's saved values live, so they can be removed with it.
    static func stateKey(_ sourceId: String) -> String { "paperback.state.\(sourceId)" }

    // MARK: Bytes between Swift and JavaScript

    /// Hands bytes to JavaScript as an ArrayBuffer. JavaScriptCore frees the copy when it is done with it.
    private static func arrayBuffer(_ data: Data, in context: JSContext) -> JSValue? {
        let count = data.count
        let bytes = UnsafeMutableRawPointer.allocate(byteCount: max(count, 1), alignment: 16)
        data.copyBytes(to: UnsafeMutableRawBufferPointer(start: bytes, count: count))
        guard let object = JSObjectMakeArrayBufferWithBytesNoCopy(
            context.jsGlobalContextRef, bytes, count, { pointer, _ in pointer?.deallocate() }, nil, nil) else { return nil }
        return JSValue(jsValueRef: object, in: context)
    }

    /// Reads UTF-8 text straight out of an ArrayBuffer.
    private static func text(in buffer: JSValue, offset: Int, length: Int) -> String {
        guard length > 0, offset >= 0, let context = buffer.context?.jsGlobalContextRef,
              let object = JSValueToObject(context, buffer.jsValueRef, nil) else { return "" }
        let size = JSObjectGetArrayBufferByteLength(context, object, nil)
        guard offset + length <= size, let base = JSObjectGetArrayBufferBytesPtr(context, object, nil) else { return "" }
        let text = String(decoding: UnsafeRawBufferPointer(start: base + offset, count: length), as: UTF8.self)
        return text.hasPrefix("\u{FEFF}") ? String(text.dropFirst()) : text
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
            var bytes: Data?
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
                // The log also shows where a redirect led: that is often what explains a missing page.
                let final = response.url?.absoluteString ?? req.url
                let shown = final == url.absoluteString || final == req.url ? req.url : "\(req.url) → \(final)"
                RequestLog.shared.add(self.sourceId, method: req.method, url: shown, status: response.status,
                                      body: req.body, response: RequestLog.excerpt(response.data))
                let object: [String: Any] = [
                    "status": response.status,
                    "headers": response.headers,
                    "url": response.url?.absoluteString ?? req.url,
                    "mimeType": response.headers.first { $0.key.lowercased() == "content-type" }?.value ?? "",
                ]
                payload = String(decoding: try JSONSerialization.data(withJSONObject: object), as: UTF8.self)
                bytes = response.data
            } catch {
                payload = error.localizedDescription
                RequestLog.shared.add(self.sourceId, method: "?", url: json.prefix(200).description, status: nil, body: nil,
                                      response: nil, error: error.localizedDescription)
            }
            let body = bytes
            self.queue.async {
                var arguments: [Any] = [requestId, body != nil, payload]
                if let body {
                    guard let buffer = Self.arrayBuffer(body, in: self.context) else {
                        _ = self.context.objectForKeyedSubscript("__pb_settle")?.call(withArguments: [requestId, false, "Out of memory"])
                        return
                    }
                    arguments.append(buffer)
                }
                _ = self.context.objectForKeyedSubscript("__pb_settle")?.call(withArguments: arguments)
            }
        }
    }
}
