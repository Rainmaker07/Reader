import Foundation
import SwiftSoup

/// Host for Aidoku sources built with the original `aidoku-rs` ABI (descriptor-based imports:
/// `std`, `net`, `html`, `json`, `defaults`, `aidoku`, `env`).
/// Imports are resolved by name; anything unknown is stubbed so the module still instantiates.
final class AidokuRuntime: @unchecked Sendable {
    // MARK: Host values

    enum HTMLNode {
        case element(Element)
        case elements(Elements)
    }

    final class NetRequest {
        var method: String
        var url: String = ""
        var headers: [String: String] = [:]
        var body: Data?
        var response: HTTP.Response?
        var bytesRead = 0
        init(method: String) { self.method = method }
    }

    enum Value {
        case null
        case int(Int64)
        case float(Double)
        case string(String)
        case bool(Bool)
        case array([Value])
        case object([String: Value])
        case date(Double)
        case html(HTMLNode)
        case request(NetRequest)

        var kind: Int32 {
            switch self {
            case .null: 0
            case .int: 1
            case .float: 2
            case .string: 3
            case .bool: 4
            case .array: 5
            case .object: 6
            case .date: 7
            case .html: 8
            case .request: 9
            }
        }

        var string: String? {
            switch self {
            case .string(let s): s
            case .int(let i): String(i)
            case .float(let f): String(f)
            case .bool(let b): String(b)
            case .html(let node): try? AidokuRuntime.text(of: node)
            default: nil
            }
        }

        var int: Int64? {
            switch self {
            case .int(let i): i
            case .float(let f): f.clampedInt64
            case .bool(let b): b ? 1 : 0
            case .string(let s): Int64(s.trimmingCharacters(in: .whitespaces)) ?? Double(s.trimmingCharacters(in: .whitespaces)).map { $0.clampedInt64 }
            case .date(let d): d.clampedInt64
            default: nil
            }
        }

        var double: Double? {
            switch self {
            case .int(let i): Double(i)
            case .float(let f): f
            case .date(let d): d
            case .bool(let b): b ? 1 : 0
            case .string(let s): Double(s.trimmingCharacters(in: .whitespaces))
            default: nil
            }
        }

        var bool: Bool {
            switch self {
            case .bool(let b): b
            case .int(let i): i != 0
            case .float(let f): f != 0
            case .string(let s): ["true", "1", "yes"].contains(s.lowercased())
            case .null: false
            default: true
            }
        }

        subscript(key: String) -> Value? {
            if case .object(let o) = self { return o[key] }
            return nil
        }

        var array: [Value]? {
            switch self {
            case .array(let a): a
            case .html(.elements(let els)): els.array().map { .html(.element($0)) }
            default: nil
            }
        }

        init(json: Any) {
            switch json {
            case let n as NSNumber:
                if CFGetTypeID(n) == CFBooleanGetTypeID() { self = .bool(n.boolValue) }
                else if CFNumberIsFloatType(n as CFNumber) { self = .float(n.doubleValue) }
                else { self = .int(n.int64Value) }
            case let s as String: self = .string(s)
            case let a as [Any]: self = .array(a.map(Value.init(json:)))
            case let o as [String: Any]: self = .object(o.mapValues(Value.init(json:)))
            default: self = .null
            }
        }

        var plist: Any? {
            switch self {
            case .null: nil
            case .int(let i): i
            case .float(let f): f
            case .string(let s): s
            case .bool(let b): b
            case .date(let d): d
            case .array(let a): a.compactMap(\.plist)
            case .object(let o): o.compactMapValues(\.plist)
            case .html, .request: nil
            }
        }
    }

    let sourceId: String
    private let queue: DispatchQueue
    private var engine: WasmEngine!
    private var values: [Int32: Value] = [:]
    private var nextId: Int32 = 1
    private let defaultsPrefix: String

    init(sourceId: String, wasm: [UInt8]) throws {
        self.sourceId = sourceId
        defaultsPrefix = AidokuSettings.legacyKey(sourceId, "")
        queue = DispatchQueue(label: "aidoku.\(sourceId)", qos: .userInitiated)
        var failure: Error?
        queue.sync {
            do {
                self.engine = try WasmEngine(bytes: wasm) { [unowned self] module, name, args in
                    try self.handle(module, name, args)
                }
                if self.engine.hasExport("initialize") { _ = try self.engine.call("initialize", []) }
            } catch { failure = error }
        }
        if let failure { throw failure }
        _ = exports // settle the lazy value before other threads can see it
    }

    /// The functions the module offers. Read once: views and every image request ask for it.
    private(set) lazy var exports: Set<String> = Set(engine.binary.exports.keys)

    /// Runs `body` on the runtime's queue. Host values created during the call are released afterwards.
    func run<T>(_ body: @escaping (AidokuRuntime) throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            queue.async {
                defer { self.values.removeAll(keepingCapacity: true) }
                do { continuation.resume(returning: try body(self)) } catch { continuation.resume(throwing: error) }
            }
        }
    }

    // MARK: Value table

    func store(_ value: Value) -> Int32 {
        let id = nextId
        nextId = nextId == Int32.max ? 1 : nextId + 1
        values[id] = value
        return id
    }

    func value(_ rid: Int32) -> Value? { rid < 0 ? nil : values[rid] }

    func call(_ export: String, _ args: [Int32]) throws -> Value? {
        let result = try engine.call(export, args.map { .i32($0) })
        guard let rid = result.first?.i32, rid >= 0 else { return nil }
        return value(rid)
    }

    // MARK: Import dispatch

    private func handle(_ module: String, _ name: String, _ a: [WasmArg]) throws -> [WasmArg] {
        func str(_ p: Int, _ l: Int) -> String { engine.readString(a[p].i32, a[l].i32) }
        func ret(_ v: Int32) -> [WasmArg] { [.i32(v)] }
        func put(_ v: Value?) -> [WasmArg] { ret(v.map(store) ?? -1) }
        func node(_ i: Int) -> HTMLNode? { if case .html(let n)? = value(a[i].i32) { return n } else { return nil } }
        func element(_ i: Int) -> Element? {
            switch node(i) {
            case .element(let e)?: e
            case .elements(let els)?: els.first()
            default: nil
            }
        }

        switch (module, name) {
        // ---------- env ----------
        case ("env", "print"):
            print("[\(sourceId)] \(str(0, 1))")
            return []
        case ("env", "abort"):
            throw SourceError("Source aborted")

        // ---------- std ----------
        case ("std", "copy"): return put(value(a[0].i32))
        case ("std", "destroy"): values[a[0].i32] = nil; return []
        case ("std", "create_null"): return put(.null)
        case ("std", "create_int"): return put(.int(a[0].i64))
        case ("std", "create_float"): return put(.float(a[0].double))
        case ("std", "create_string"): return put(.string(str(0, 1)))
        case ("std", "create_bool"): return put(.bool(a[0].i32 != 0))
        case ("std", "create_object"): return put(.object([:]))
        case ("std", "create_array"): return put(.array([]))
        case ("std", "create_date"): return put(.date(a[0].double))
        case ("std", "typeof"): return ret(value(a[0].i32)?.kind ?? 0)
        case ("std", "string_len"):
            if case .string(let s)? = value(a[0].i32) { return ret(Int32(s.utf8.count)) }
            return ret(-1)
        case ("std", "read_string"):
            if case .string(let s)? = value(a[0].i32), a[2].i32 >= 0, Int(a[2].i32) <= s.utf8.count {
                engine.write(s.utf8.prefix(Int(a[2].i32)), to: a[1].i32)
            }
            return []
        case ("std", "read_int"): return [.i64(value(a[0].i32)?.int ?? 0)]
        case ("std", "read_float"): return [.f64(value(a[0].i32)?.double ?? 0)]
        case ("std", "read_bool"): return ret(value(a[0].i32)?.bool == true ? 1 : 0)
        case ("std", "read_date"): return [.f64(value(a[0].i32)?.double ?? -1)]
        case ("std", "read_date_string"):
            guard case .string(let s)? = value(a[0].i32) else { return [.f64(-1)] }
            let format = str(1, 2)
            let locale = a.count > 4 ? str(3, 4) : ""
            let zone = a.count > 6 ? str(5, 6) : ""
            return [.f64(Self.parseDate(s, format: format, locale: locale, timeZone: zone) ?? -1)]
        case ("std", "object_len"):
            if case .object(let o)? = value(a[0].i32) { return ret(Int32(o.count)) }
            return ret(0)
        case ("std", "object_get"): return put(value(a[0].i32)?[str(1, 2)])
        case ("std", "object_set"):
            if case .object(var o)? = value(a[0].i32), let v = value(a[3].i32) {
                values[a[0].i32] = .null // drop the table's copy so the edit below happens in place
                o[str(1, 2)] = v
                values[a[0].i32] = .object(o)
            }
            return []
        case ("std", "object_remove"):
            if case .object(var o)? = value(a[0].i32) {
                values[a[0].i32] = .null
                o[str(1, 2)] = nil
                values[a[0].i32] = .object(o)
            }
            return []
        case ("std", "object_keys"):
            if case .object(let o)? = value(a[0].i32) { return put(.array(o.keys.sorted().map { .string($0) })) }
            return put(.array([]))
        case ("std", "object_values"):
            if case .object(let o)? = value(a[0].i32) { return put(.array(o.keys.sorted().compactMap { o[$0] })) }
            return put(.array([]))
        case ("std", "array_len"): return ret(Int32(value(a[0].i32)?.array?.count ?? 0))
        case ("std", "array_get"):
            guard let arr = value(a[0].i32)?.array, a[1].int >= 0, a[1].int < arr.count else { return ret(-1) }
            return put(arr[a[1].int])
        case ("std", "array_set"):
            if case .array(var arr)? = value(a[0].i32), a[1].int >= 0, a[1].int < arr.count, let v = value(a[2].i32) {
                values[a[0].i32] = .null
                arr[a[1].int] = v
                values[a[0].i32] = .array(arr)
            }
            return []
        case ("std", "array_append"):
            if case .array(var arr)? = value(a[0].i32), let v = value(a[1].i32) {
                values[a[0].i32] = .null
                arr.append(v)
                values[a[0].i32] = .array(arr)
            }
            return []
        case ("std", "array_remove"):
            if case .array(var arr)? = value(a[0].i32), a[1].int >= 0, a[1].int < arr.count {
                values[a[0].i32] = .null
                arr.remove(at: a[1].int)
                values[a[0].i32] = .array(arr)
            }
            return []

        // ---------- net ----------
        case ("net", "init"):
            let methods = ["GET", "POST", "HEAD", "PUT", "DELETE", "PATCH", "OPTIONS", "CONNECT", "TRACE"]
            return put(.request(NetRequest(method: methods.indices.contains(a[0].int) ? methods[a[0].int] : "GET")))
        case ("net", "close"): values[a[0].i32] = nil; return []
        case ("net", "set_url"):
            if case .request(let r)? = value(a[0].i32) { r.url = str(1, 2) }
            return []
        case ("net", "set_header"):
            if case .request(let r)? = value(a[0].i32) { r.headers[str(1, 2)] = str(3, 4) }
            return []
        case ("net", "set_body"):
            if case .request(let r)? = value(a[0].i32) { r.body = Data(engine.read(a[1].i32, a[2].i32)) }
            return []
        case ("net", "set_rate_limit"), ("net", "set_rate_limit_period"):
            return []
        case ("net", "send"):
            if case .request(let r)? = value(a[0].i32) {
                r.bytesRead = 0
                // A second try that fails must not be answered with the first one's page.
                r.response = nil
                perform(r)
            }
            return []
        case ("net", "get_url"):
            if case .request(let r)? = value(a[0].i32) { return put(.string(r.response?.url?.absoluteString ?? r.url)) }
            return ret(-1)
        case ("net", "get_status_code"):
            if case .request(let r)? = value(a[0].i32) { return ret(Int32(r.response?.status ?? 0)) }
            return ret(0)
        case ("net", "get_data_size"):
            if case .request(let r)? = value(a[0].i32), let data = r.response?.data { return ret(Int32(data.count - r.bytesRead)) }
            return ret(-1)
        case ("net", "get_data"):
            // Successive reads continue where the previous one stopped, like Aidoku.
            if case .request(let r)? = value(a[0].i32), let data = r.response?.data {
                let size = Int(a[2].i32)
                if size > 0, r.bytesRead + size <= data.count {
                    let start = data.startIndex + r.bytesRead
                    engine.write(data[start..<start + size], to: a[1].i32)
                    r.bytesRead += size
                }
            }
            return []
        case ("net", "get_header"):
            if case .request(let r)? = value(a[0].i32) {
                let key = str(1, 2).lowercased()
                return put(r.response?.headers.first { $0.key.lowercased() == key }.map { .string($0.value) })
            }
            return ret(-1)
        case ("net", "json"):
            guard case .request(let r)? = value(a[0].i32), let data = r.response?.data,
                  let obj = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]) else { return ret(-1) }
            return put(Value(json: obj))
        case ("net", "html"):
            guard case .request(let r)? = value(a[0].i32), let resp = r.response else { return ret(-1) }
            return put((try? SwiftSoup.parse(resp.text, resp.url?.absoluteString ?? r.url)).map { .html(.element($0)) })

        // ---------- html ----------
        case ("html", "parse"): return put((try? SwiftSoup.parse(str(0, 1))).map { .html(.element($0)) })
        case ("html", "parse_with_uri"): return put((try? SwiftSoup.parse(str(0, 1), str(2, 3))).map { .html(.element($0)) })
        case ("html", "parse_fragment"): return put((try? SwiftSoup.parseBodyFragment(str(0, 1))).map { .html(.element($0)) })
        case ("html", "parse_fragment_with_uri"): return put((try? SwiftSoup.parseBodyFragment(str(0, 1), str(2, 3))).map { .html(.element($0)) })
        case ("html", "select"):
            let css = str(1, 2)
            switch node(0) {
            case .element(let e)?: return put((try? e.select(css)).map { .html(.elements($0)) })
            case .elements(let els)?: return put((try? els.select(css)).map { .html(.elements($0)) })
            default: return ret(-1)
            }
        case ("html", "attr"):
            let key = str(1, 2)
            switch node(0) {
            case .element(let e)?: return put(.string((try? e.attr(key)) ?? ""))
            case .elements(let els)?: return put(.string((try? els.attr(key)) ?? ""))
            default: return ret(-1)
            }
        case ("html", "first"):
            switch node(0) {
            case .elements(let els)?: return put(els.first().map { .html(.element($0)) })
            case .element(let e)?: return put(.html(.element(e)))
            default: return ret(-1)
            }
        case ("html", "last"):
            switch node(0) {
            case .elements(let els)?: return put(els.last().map { .html(.element($0)) })
            case .element(let e)?: return put(.html(.element(e)))
            default: return ret(-1)
            }
        case ("html", "next"): return put((try? element(0)?.nextElementSibling()).flatMap { $0 }.map { .html(.element($0)) })
        case ("html", "previous"): return put((try? element(0)?.previousElementSibling()).flatMap { $0 }.map { .html(.element($0)) })
        case ("html", "base_uri"): return put(element(0).map { .string($0.getBaseUri()) })
        case ("html", "body"):
            if let doc = element(0) as? Document { return put(doc.body().map { .html(.element($0)) }) }
            return ret(-1)
        case ("html", "text"):
            if case .string(let s)? = value(a[0].i32) { return put(.string(s.trimmingCharacters(in: .whitespacesAndNewlines))) }
            return put(node(0).flatMap { try? Self.text(of: $0) }.map { .string($0) })
        case ("html", "untrimmed_text"):
            if let e = element(0) { return put(.string((try? e.text(trimAndNormaliseWhitespace: false)) ?? "")) }
            return ret(-1)
        case ("html", "own_text"): return put(element(0).map { .string($0.ownText()) })
        case ("html", "data"): return put(element(0).map { .string($0.data()) })
        case ("html", "array"):
            switch node(0) {
            case .elements(let els)?: return put(.array(els.array().map { .html(.element($0)) }))
            case .element(let e)?: return put(.array([.html(.element(e))]))
            default: return ret(-1)
            }
        case ("html", "html"):
            switch node(0) {
            case .element(let e)?: return put(.string((try? e.html()) ?? ""))
            case .elements(let els)?: return put(.string((try? els.html()) ?? ""))
            default: return ret(-1)
            }
        case ("html", "outer_html"):
            switch node(0) {
            case .element(let e)?: return put(.string((try? e.outerHtml()) ?? ""))
            case .elements(let els)?: return put(.string((try? els.outerHtml()) ?? ""))
            default: return ret(-1)
            }
        case ("html", "escape"):
            return put(value(a[0].i32)?.string.map { .string(Entities.escape($0)) })  // strings or node text
        case ("html", "unescape"):
            return put(value(a[0].i32)?.string.map { .string((try? Entities.unescape($0)) ?? $0) })
        case ("html", "id"): return put(element(0).map { .string($0.id()) })
        case ("html", "tag_name"): return put(element(0).map { .string($0.tagName()) })
        case ("html", "class_name"): return put(element(0).map { .string((try? $0.className()) ?? "") })
        case ("html", "has_class"): return ret(element(0)?.hasClass(str(1, 2)) == true ? 1 : 0)
        case ("html", "has_attr"): return ret(element(0)?.hasAttr(str(1, 2)) == true ? 1 : 0)
        case ("html", "set_text"): _ = try? element(0)?.text(str(1, 2)); return ret(0)
        case ("html", "set_html"): _ = try? element(0)?.html(str(1, 2)); return ret(0)
        case ("html", "prepend"): _ = try? element(0)?.prepend(str(1, 2)); return ret(0)
        case ("html", "append"): _ = try? element(0)?.append(str(1, 2)); return ret(0)
        case ("html", "remove"): try? element(0)?.remove(); return ret(0)

        // ---------- json ----------
        case ("json", "parse"):
            let bytes = Data(engine.read(a[0].i32, a[1].i32))
            return put((try? JSONSerialization.jsonObject(with: bytes, options: [.fragmentsAllowed])).map(Value.init(json:)))

        // ---------- defaults ----------
        case ("defaults", "get"):
            let raw = UserDefaults.standard.object(forKey: defaultsPrefix + str(0, 1))
            return put(raw.map(Value.init(json:)))
        case ("defaults", "set"):
            UserDefaults.standard.set(value(a[2].i32)?.plist, forKey: defaultsPrefix + str(0, 1))
            return []

        // ---------- aidoku ----------
        case ("aidoku", "create_manga"):
            return put(createManga(a))
        case ("aidoku", "create_manga_result"):
            return put(.object(["manga": value(a[0].i32) ?? .array([]), "hasMore": .bool(a.count > 1 && a[1].i32 != 0)]))
        case ("aidoku", "create_chapter"):
            return put(createChapter(a))
        case ("aidoku", "create_page"):
            return put(.object([
                "index": .int(a[0].i64),
                "url": .string(a.count > 2 ? str(1, 2) : ""),
                "base64": .string(a.count > 4 ? str(3, 4) : ""),
                "text": .string(a.count > 6 ? str(5, 6) : ""),
            ]))
        case ("aidoku", "create_deeplink"):
            return put(.object(["manga": value(a[0].i32) ?? .null, "chapter": a.count > 1 ? (value(a[1].i32) ?? .null) : .null]))

        default:
            print("[\(sourceId)] unimplemented import \(module).\(name)")
            return []
        }
    }

    private func createManga(_ a: [WasmArg]) -> Value {
        func s(_ i: Int) -> Value { a.count > i + 1 ? .string(engine.readString(a[i].i32, a[i + 1].i32)) : .null }
        // id, cover, title, author, artist, description, url (pointer + length each)
        var object: [String: Value] = [
            "id": s(0), "cover": s(2), "title": s(4), "author": s(6), "artist": s(8), "description": s(10), "url": s(12),
        ]
        // tags: pointer to an array of string pointers, pointer to an array of lengths, count
        if a.count > 16 {
            let pointers = a[14].i32, lengths = a[15].i32, count = Int(a[16].i32)
            var tags: [Value] = []
            for i in 0..<max(0, min(count, 500)) {
                let p = engine.readInt32(pointers + Int32(i * 4))
                let l = engine.readInt32(lengths + Int32(i * 4))
                tags.append(.string(engine.readString(p, l)))
            }
            object["tags"] = .array(tags)
        }
        if a.count > 17 { object["status"] = .int(a[17].i64) }
        if a.count > 18 { object["nsfw"] = .int(a[18].i64) }
        if a.count > 19 { object["viewer"] = .int(a[19].i64) }
        return .object(object)
    }

    private func createChapter(_ a: [WasmArg]) -> Value {
        func s(_ i: Int) -> Value { a.count > i + 1 ? .string(engine.readString(a[i].i32, a[i + 1].i32)) : .null }
        // id, title, volume (f32), chapter (f32), date (f64), scanlator, url, lang
        guard a.count >= 13 else { return .object(["id": s(0)]) }
        return .object([
            "id": s(0), "title": s(2), "volume": .float(a[4].double), "chapter": .float(a[5].double),
            "dateUpdated": .float(a[6].double), "scanlator": s(7), "url": s(9), "lang": s(11),
        ])
    }

    private func perform(_ request: NetRequest) {
        guard let url = URL(string: request.url) ?? URL(string: request.url.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? "") else { return }
        SiteMemory.note(sourceId, url: url)
        var urlRequest = URLRequest(url: url)
        urlRequest.httpMethod = request.method
        request.headers.forEach { urlRequest.setValue($1, forHTTPHeaderField: $0) }
        urlRequest.httpBody = request.body
        switch HTTP.sendBlocking(urlRequest) {
        case .success(let response):
            request.response = response
            RequestLog.shared.add(sourceId, method: request.method, url: request.url, status: response.status,
                                  body: request.body.map { String(decoding: $0.prefix(2048), as: UTF8.self) }, response: RequestLog.excerpt(response.data))
        case .failure(let error):
            RequestLog.shared.add(sourceId, method: request.method, url: request.url, status: nil, body: nil,
                                  response: nil, error: error.localizedDescription)
        }
    }

    static func text(of node: HTMLNode) throws -> String {
        switch node {
        case .element(let e): try e.text()
        case .elements(let els): try els.text()
        }
    }

    static func parseDate(_ string: String, format: String, locale: String, timeZone: String) -> Double? {
        let zone = timeZone.isEmpty ? TimeZone.current : TimeZone(identifier: timeZone) ?? TimeZone(abbreviation: timeZone) ?? .current
        return SourceDates.parse(string, format: format, locale: locale, zone: zone)?.timeIntervalSince1970
    }
}

/// Reads the dates sources find on pages. Making a `DateFormatter` is slow and a chapter list needs one date per
/// row, so formatters are kept and reused.
enum SourceDates {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var formatters: [String: DateFormatter] = [:]

    static func parse(_ text: String, format: String, locale: String, zone: TimeZone) -> Date? {
        lock.lock()
        defer { lock.unlock() }
        let key = "\(format)|\(locale)|\(zone.identifier)"
        let formatter: DateFormatter
        if let known = formatters[key] {
            formatter = known
        } else {
            formatter = DateFormatter()
            formatter.locale = Locale(identifier: locale.isEmpty ? "en_US_POSIX" : locale)
            formatter.dateFormat = format
            formatter.timeZone = zone
            if formatters.count >= 50 { formatters.removeAll() }
            formatters[key] = formatter
        }
        return formatter.date(from: text.trimmingCharacters(in: .whitespacesAndNewlines))
    }
}
