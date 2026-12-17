import Foundation

/// Shared networking for every source runtime. Cookies are shared with web views via HTTPCookieStorage.
enum HTTP {
    static let userAgent = "Mozilla/5.0 (iPhone; CPU iPhone OS 26_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/26.0 Mobile/15E148 Safari/604.1"

    static let session: URLSession = {
        let config = URLSessionConfiguration.default
        config.httpCookieStorage = .shared
        config.httpShouldSetCookies = true
        config.requestCachePolicy = .useProtocolCachePolicy
        config.urlCache = URLCache(memoryCapacity: 32 << 20, diskCapacity: 512 << 20)
        config.timeoutIntervalForRequest = 30
        config.httpAdditionalHeaders = ["User-Agent": userAgent]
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

    static func send(_ request: URLRequest) async throws -> Response {
        var request = request
        if request.value(forHTTPHeaderField: "User-Agent") == nil {
            request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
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
