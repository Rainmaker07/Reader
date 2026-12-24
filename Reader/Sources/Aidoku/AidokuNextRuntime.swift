import CoreGraphics
import CoreText
import Foundation
import ImageIO
import JavaScriptCore
import SwiftSoup
import UIKit
import UniformTypeIdentifiers

/// Host for Aidoku sources built with the 2025 `aidoku-rs` API.
///
/// Interface (from the MIT-licensed aidoku-rs crate):
/// * arguments are passed as descriptors to byte buffers (postcard-encoded, or raw UTF-8 for queries)
///   that the source reads with `std.buffer_len` / `std.read_buffer`;
/// * results come back as a pointer to `[len: i32][cap: i32][postcard…]` (len includes the header),
///   or a negative error code, or an error block `[-1][cap][len][message…]`; the host frees them
///   with the exported `free_result`;
/// * HTML, requests, images and JS contexts live in a host-side descriptor table.
final class AidokuNextRuntime: @unchecked Sendable {
    enum Value {
        case buffer(Data)
        case node(Node)
        case elements(Elements)
        case nodes([Node])
        case request(Request)
        case image(CGImage)
        case canvas(Canvas)
        case js(JSContext)
        case font(CTFont)
        case webview(HeadlessWebView)
    }

    final class Request: @unchecked Sendable {
        var method = "GET"
        var url: String?
        var headers: [String: String] = [:]
        var body: Data?
        var timeout: TimeInterval = 30
        var response: HTTP.Response?
        var failed = false
    }

    final class Canvas {
        let context: CGContext
        let width: Int
        let height: Int
        var translate = CGPoint.zero
        var scale = CGSize(width: 1, height: 1)
        var rotation: CGFloat = 0

        init?(width: Int, height: Int) {
            guard width > 0, height > 0,
                  let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
            context = ctx
            self.width = width
            self.height = height
        }

        /// Runs `body` with a top-left origin and the transform the source set
        /// (a point `p` ends up at `rotate(scale * (p + translate))`).
        func withTransform(_ body: (CGContext) -> Void) {
            context.saveGState()
            context.translateBy(x: 0, y: CGFloat(height))
            context.scaleBy(x: 1, y: -1)
            context.rotate(by: rotation)
            context.scaleBy(x: scale.width, y: scale.height)
            context.translateBy(x: translate.x, y: translate.y)
            body(context)
            context.restoreGState()
        }

        /// Draws `image` (optionally cropped to `source`, top-left coordinates) into `dest` (top-left coordinates).
        func draw(_ image: CGImage, source: CGRect?, dest: CGRect) {
            var img = image
            if let source, let cropped = image.cropping(to: source.integral) { img = cropped }
            withTransform { ctx in
                ctx.interpolationQuality = .high
                // The context is flipped, so flip back locally to draw the image upright.
                ctx.translateBy(x: dest.minX, y: dest.maxY)
                ctx.scaleBy(x: 1, y: -1)
                ctx.draw(img, in: CGRect(x: 0, y: 0, width: dest.width, height: dest.height))
            }
        }
    }

    let sourceId: String
    private let queue: DispatchQueue
    var engine: WasmEngine!
    var values: [Int32: Value] = [:]
    private var nextId: Int32 = 1
    /// Pace requested by the source through `net.set_rate_limit`.
    var rateInterval: TimeInterval?
    /// Values the source sent with `env.send_partial_result` during the current call.
    var partials: [Data] = []
    /// The last exception a source's JavaScript threw, shown when the source reports a JS failure.
    var lastJSError: String?

    init(sourceId: String, wasm: [UInt8]) throws {
        self.sourceId = sourceId
        queue = DispatchQueue(label: "aidoku2.\(sourceId)", qos: .userInitiated)
        var failure: Error?
        queue.sync {
            do {
                self.engine = try WasmEngine(bytes: wasm) { [unowned self] module, name, args in
                    try self.handle(module, name, args)
                }
                if self.engine.hasExport("start") { _ = try self.engine.call("start", []) }
            } catch { failure = error }
        }
        if let failure { throw failure }
        _ = exports // settle the lazy value before other threads can see it
    }

    /// The functions the module offers. Read once: views and every image request ask for it.
    private(set) lazy var exports: Set<String> = Set(engine.binary.exports.keys)

    func run<T>(_ body: @escaping (AidokuNextRuntime) throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            queue.async {
                // Only the home page reads these; other calls may send them too.
                defer { self.partials = [] }
                do { continuation.resume(returning: try body(self)) } catch { continuation.resume(throwing: error) }
            }
        }
    }

    // MARK: Descriptor table

    @discardableResult
    func store(_ value: Value) -> Int32 {
        let id = nextId
        nextId = nextId >= Int32.max - 1 ? 1 : nextId + 1
        values[id] = value
        return id
    }

    func store(postcard: (inout PostcardWriter) -> Void) -> Int32 {
        var w = PostcardWriter()
        postcard(&w)
        return store(.buffer(w.data))
    }

    func value(_ rid: Int32) -> Value? { rid <= 0 ? nil : values[rid] }
    func destroy(_ rid: Int32) { values[rid] = nil }

    func image(_ rid: Int32) -> CGImage? {
        if case .image(let img)? = value(rid) { return img }
        return nil
    }

    func request(_ rid: Int32) -> Request? {
        if case .request(let r)? = value(rid) { return r }
        return nil
    }

    // MARK: Calling exports

    /// Calls an export that returns an encoded result and returns its postcard payload.
    func callForResult(_ export: String, _ args: [Int32]) throws -> Data {
        guard exports.contains(export) else { throw SourceError("Source does not implement \(export)") }
        let raw = try engine.call(export, args.map { .i32($0) }).first?.i32 ?? -1
        guard raw > 0 else { throw error(code: raw, export: export) }
        let len = engine.readInt32(raw)
        defer {
            if exports.contains("free_result") { _ = try? engine.call("free_result", [.i32(raw)]) }
        }
        if len == -1 {
            let total = engine.readInt32(raw + 8)
            let message = engine.readString(raw + 12, max(0, total - 12))
            throw SourceError(message.isEmpty ? "The source reported an error" : message)
        }
        guard len >= 8 else { throw SourceError("Malformed result from \(export)") }
        return Data(engine.read(raw + 8, len - 8))
    }

    private func error(code: Int32, export: String) -> SourceError {
        switch code {
        case -2: SourceError("This source does not support that feature")
        case -3: SourceError("Network request failed")
        case -4: SourceError("The source could not parse the page")
        case -5: SourceError(lastJSError.map { "The source's JavaScript failed: \($0)" } ?? "The source's JavaScript failed")
        case -9: SourceError("The source could not read its input")
        default: SourceError("\(export) failed (code \(code))")
        }
    }

    func decodeInt32(_ data: Data) throws -> Int32 {
        var r = PostcardReader(data)
        return try r.i32()
    }

    // MARK: Import dispatch

    private func handle(_ module: String, _ name: String, _ a: [WasmArg]) throws -> [WasmArg] {
        func str(_ p: Int, _ l: Int) -> String { engine.readString(a[p].i32, a[l].i32) }
        func ret(_ v: Int32) -> [WasmArg] { [.i32(v)] }
        func put(_ v: Value?, missing: Int32 = -1) -> [WasmArg] { ret(v.map { store($0) } ?? missing) }
        func string(_ s: String?, missing: Int32 = -1) -> [WasmArg] { put(s.map { .buffer(Data($0.utf8)) }, missing: missing) }
        func node(_ i: Int) -> Node? {
            switch value(a[i].i32) {
            case .node(let n)?: n
            case .elements(let els)?: els.first()
            case .nodes(let list)?: list.first
            default: nil
            }
        }
        func element(_ i: Int) -> Element? { node(i) as? Element }

        switch (module, name) {
        // ---------- env ----------
        case ("env", "print"):
            print("[\(sourceId)] \(str(0, 1))")
            return []
        case ("env", "abort"):
            throw SourceError("Source aborted")
        case ("env", "sleep"):
            Thread.sleep(forTimeInterval: Double(max(0, a[0].i32)))
            return []
        case ("env", "send_partial_result"):
            let pointer = a[0].i32
            if pointer > 0 {
                let len = Int(engine.readInt32(pointer))
                if len >= 8 { partials.append(Data(engine.read(pointer + 8, Int32(len - 8)))) }
            }
            return []

        // ---------- std ----------
        case ("std", "destroy"):
            values[a[0].i32] = nil
            return []
        case ("std", "buffer_len"):
            if case .buffer(let d)? = value(a[0].i32) { return ret(Int32(d.count)) }
            return ret(-1)
        case ("std", "read_buffer"):
            guard case .buffer(let d)? = value(a[0].i32) else { return ret(-1) }
            let len = Int(a[2].i32)
            guard len >= 0, len <= d.count else { return ret(-2) }
            engine.write(d.prefix(len), to: a[1].i32)
            return ret(0)
        case ("std", "current_date"):
            return [.f64(Date().timeIntervalSince1970)]
        case ("std", "utc_offset"):
            return [.i64(Int64(TimeZone.current.secondsFromGMT()))]
        case ("std", "parse_date"):
            let zoneName = str(6, 7)
            let zone: TimeZone
            switch zoneName {
            case "", "UTC": zone = .gmt
            case "current": zone = .current
            default: zone = TimeZone(identifier: zoneName) ?? TimeZone(abbreviation: zoneName) ?? .gmt
            }
            guard let date = SourceDates.parse(str(0, 1), format: str(2, 3), locale: str(4, 5), zone: zone) else { return [.f64(-5)] }
            return [.f64(date.timeIntervalSince1970)]

        // ---------- defaults ----------
        case ("defaults", "get"):
            guard let data = UserDefaults.standard.data(forKey: AidokuSettings.nextKey(sourceId, str(0, 1))) else { return ret(-1) }
            return put(.buffer(data))
        case ("defaults", "set"):
            let key = AidokuSettings.nextKey(sourceId, str(0, 1))
            let kind = a[2].i32, pointer = a[3].i32
            if kind == 6 || pointer <= 0 {
                UserDefaults.standard.removeObject(forKey: key)
            } else {
                let len = engine.readInt32(pointer)
                guard len >= 8 else { return ret(-2) }
                UserDefaults.standard.set(Data(engine.read(pointer + 8, Int32(len - 8))), forKey: key)
            }
            return ret(0)

        // ---------- net ----------
        case ("net", "init"):
            let methods = ["GET", "POST", "PUT", "HEAD", "DELETE", "PATCH", "OPTIONS", "CONNECT", "TRACE"]
            let r = Request()
            r.method = methods.indices.contains(a[0].int) ? methods[a[0].int] : "GET"
            return put(.request(r))
        case ("net", "set_url"):
            guard let r = request(a[0].i32) else { return ret(-1) }
            r.url = str(1, 2)
            return ret(0)
        case ("net", "set_header"):
            guard let r = request(a[0].i32) else { return ret(-1) }
            r.headers[str(1, 2)] = str(3, 4)
            return ret(0)
        case ("net", "set_body"):
            guard let r = request(a[0].i32) else { return ret(-1) }
            r.body = Data(engine.read(a[1].i32, a[2].i32))
            return ret(0)
        case ("net", "set_timeout"):
            guard let r = request(a[0].i32) else { return ret(-1) }
            r.timeout = max(1, a[1].double)
            return ret(0)
        case ("net", "set_rate_limit"):
            // permits per period; unit 0 seconds, 1 minutes, 2 hours
            let permits = max(1, Double(a[0].i32)), period = max(0, Double(a[1].i32))
            let unit: Double = a[2].i32 == 2 ? 3600 : a[2].i32 == 1 ? 60 : 1
            rateInterval = period * unit / permits
            return []
        case ("net", "send"):
            guard let r = request(a[0].i32) else { return ret(-1) }
            guard r.url != nil else { return ret(-9) }
            Self.perform([r], minInterval: rateInterval, sourceId: sourceId)
            return ret(r.failed ? -10 : 0)
        case ("net", "send_all"):
            let count = max(0, Int(a[1].i32))
            let requests = (0..<count).compactMap { request(engine.readInt32(a[0].i32 + Int32($0 * 4))) }
            Self.perform(requests, minInterval: rateInterval, sourceId: sourceId)
            return ret(requests.contains { $0.failed } ? -10 : 0)
        case ("net", "data_len"):
            guard let r = request(a[0].i32) else { return ret(-1) }
            guard let data = r.response?.data else { return ret(-8) }
            return ret(Int32(data.count))
        case ("net", "read_data"):
            guard let r = request(a[0].i32) else { return ret(-1) }
            guard let data = r.response?.data else { return ret(-8) }
            let size = Int(a[2].i32)
            guard size >= 0, size <= data.count else { return ret(-6) }
            engine.write(data.prefix(size), to: a[1].i32)
            return ret(0)
        case ("net", "get_image"):
            guard let r = request(a[0].i32) else { return ret(-1) }
            guard let data = r.response?.data else { return ret(-8) }
            guard let img = Self.cgImage(data) else { return ret(-12) }
            return put(.image(img))
        case ("net", "get_header"):
            guard let r = request(a[0].i32) else { return ret(-1) }
            guard let resp = r.response else { return ret(-8) }
            let key = str(1, 2).lowercased()
            return string(resp.headers.first { $0.key.lowercased() == key }?.value, missing: -7)
        case ("net", "get_status_code"):
            guard let r = request(a[0].i32) else { return ret(-1) }
            guard let resp = r.response else { return ret(-8) }
            return ret(Int32(resp.status))
        case ("net", "get_url"):
            guard let r = request(a[0].i32) else { return ret(-1) }
            return string(r.response?.url?.absoluteString ?? r.url, missing: -9)
        case ("net", "html"):
            guard let r = request(a[0].i32) else { return ret(-1) }
            guard let resp = r.response else { return ret(-8) }
            guard let doc = try? SwiftSoup.parse(Self.decodeText(resp.data), resp.url?.absoluteString ?? r.url ?? "") else { return ret(-5) }
            return put(.node(doc))

        // ---------- html ----------
        case ("html", "parse"), ("html", "parse_fragment"):
            let html = str(0, 1), base = str(2, 3)
            let doc = name == "parse" ? try? SwiftSoup.parse(html, base) : try? SwiftSoup.parseBodyFragment(html, base)
            return put(doc.map { .node($0) }, missing: -3)
        case ("html", "escape"):
            return string(Entities.escape(str(0, 1)))
        case ("html", "unescape"):
            let text = str(0, 1)
            return string((try? Entities.unescape(text)) ?? text)
        case ("html", "kind"):
            switch value(a[0].i32) {
            case .elements?: return ret(6)
            case .node(let n)?:
                if n is Document { return ret(7) }
                if n is Element { return ret(5) }
                if n is TextNode { return ret(2) }
                if n is DataNode { return ret(3) }
                if n is Comment { return ret(4) }
                return ret(1)
            default: return ret(0)
            }
        case ("html", "select"):
            let query = str(1, 2)
            switch value(a[0].i32) {
            case .node(let n as Element)?: return put((try? n.select(query)).map { .elements($0) }, missing: -4)
            case .elements(let els)?: return put((try? els.select(query)).map { .elements($0) }, missing: -4)
            default: return ret(-1)
            }
        case ("html", "select_first"):
            let query = str(1, 2)
            let found: Element?
            switch value(a[0].i32) {
            case .node(let n as Element)?: found = try? n.select(query).first()
            case .elements(let els)?: found = try? els.select(query).first()
            default: return ret(-1)
            }
            return put(found.map { .node($0) }, missing: -5)
        case ("html", "attr"):
            let key = str(1, 2)
            switch value(a[0].i32) {
            case .elements(let els)?: return string(try? els.attr(key))
            default:
                guard let n = node(0) else { return ret(-1) }
                return string(try? n.attr(key))
            }
        case ("html", "has_attr"):
            let key = str(1, 2)
            if case .elements(let els)? = value(a[0].i32) { return ret(els.hasAttr(key) ? 1 : 0) }
            return ret(node(0)?.hasAttr(key) == true ? 1 : 0)
        case ("html", "has_class"):
            let cls = str(1, 2)
            if case .elements(let els)? = value(a[0].i32) { return ret(els.hasClass(cls) ? 1 : 0) }
            return ret(element(0)?.hasClass(cls) == true ? 1 : 0)
        case ("html", "set_attr"):
            _ = try? node(0)?.attr(str(1, 2), str(3, 4))
            return ret(0)
        case ("html", "remove_attr"):
            _ = try? node(0)?.removeAttr(str(1, 2))
            return ret(0)
        case ("html", "add_class"):
            _ = try? element(0)?.addClass(str(1, 2))
            return ret(0)
        case ("html", "remove_class"):
            _ = try? element(0)?.removeClass(str(1, 2))
            return ret(0)
        case ("html", "set_text"):
            _ = try? element(0)?.text(str(1, 2))
            return ret(0)
        case ("html", "set_html"):
            _ = try? element(0)?.html(str(1, 2))
            return ret(0)
        case ("html", "prepend"):
            _ = try? element(0)?.prepend(str(1, 2))
            return ret(0)
        case ("html", "append"):
            _ = try? element(0)?.append(str(1, 2))
            return ret(0)
        case ("html", "remove"):
            try? node(0)?.remove()
            return ret(0)
        case ("html", "text"):
            switch value(a[0].i32) {
            case .elements(let els)?: return string(try? els.text())
            case .node(let n as Element)?: return string(try? n.text())
            case .node(let n as TextNode)?: return string(n.text().trimmingCharacters(in: .whitespacesAndNewlines))
            case .node?: return string("")
            default: return ret(-1)
            }
        case ("html", "untrimmed_text"):
            switch value(a[0].i32) {
            case .elements(let els)?: return string(els.array().compactMap { try? $0.text(trimAndNormaliseWhitespace: false) }.joined(separator: " "))
            case .node(let n as Element)?: return string(try? n.text(trimAndNormaliseWhitespace: false))
            case .node(let n as TextNode)?: return string(n.getWholeText())
            default: return ret(-1)
            }
        case ("html", "own_text"): return string(element(0)?.ownText())
        case ("html", "data"):
            if let dataNode = node(0) as? DataNode { return string(dataNode.getWholeData()) }
            return string(element(0)?.data())
        case ("html", "id"): return string(element(0)?.id())
        case ("html", "tag_name"): return string(element(0)?.tagName() ?? node(0)?.nodeName())
        case ("html", "class_name"): return string(try? element(0)?.className())
        case ("html", "base_uri"): return string(node(0)?.getBaseUri())
        case ("html", "html"):
            switch value(a[0].i32) {
            case .elements(let els)?: return string(try? els.html())
            case .node(let n as Element)?: return string(try? n.html())
            case .node(let n)?: return string(try? n.outerHtml())
            default: return ret(-1)
            }
        case ("html", "outer_html"):
            switch value(a[0].i32) {
            case .elements(let els)?: return string(try? els.outerHtml())
            case .node(let n)?: return string(try? n.outerHtml())
            default: return ret(-1)
            }
        case ("html", "children"):
            guard let e = element(0) else { return ret(-1) }
            return put(.elements(e.children()))
        case ("html", "child_nodes"):
            guard let n = node(0) else { return ret(-1) }
            return put(.nodes(n.getChildNodes()))
        case ("html", "siblings"):
            guard let n = node(0) else { return ret(-1) }
            if let e = n as? Element { return put(.elements(e.siblingElements())) }
            return put(.nodes(n.siblingNodes()))
        case ("html", "parent"):
            return put(node(0)?.parent().map { .node($0) }, missing: -5)
        case ("html", "next"):
            if let e = element(0) { return put((try? e.nextElementSibling()).flatMap { $0 }.map { .node($0) }, missing: -5) }
            return put(node(0)?.nextSibling().map { .node($0) }, missing: -5)
        case ("html", "previous"):
            if let e = element(0) { return put((try? e.previousElementSibling()).flatMap { $0 }.map { .node($0) }, missing: -5) }
            return put(node(0)?.previousSibling().map { .node($0) }, missing: -5)
        case ("html", "first"):
            switch value(a[0].i32) {
            case .elements(let els)?: return put(els.first().map { .node($0) }, missing: -5)
            case .nodes(let list)?: return put(list.first.map { .node($0) }, missing: -5)
            case .node(let n)?: return put(.node(n))
            default: return ret(-1)
            }
        case ("html", "last"):
            switch value(a[0].i32) {
            case .elements(let els)?: return put(els.last().map { .node($0) }, missing: -5)
            case .nodes(let list)?: return put(list.last.map { .node($0) }, missing: -5)
            case .node(let n)?: return put(.node(n))
            default: return ret(-1)
            }
        case ("html", "get"):
            let index = a[1].int
            switch value(a[0].i32) {
            case .elements(let els)? where index >= 0 && index < els.size(): return put(.node(els.get(index)))
            case .nodes(let list)? where index >= 0 && index < list.count: return put(.node(list[index]))
            case .elements?, .nodes?: return ret(-5)
            default: return ret(-1)
            }
        case ("html", "size"):
            switch value(a[0].i32) {
            case .elements(let els)?: return ret(Int32(els.size()))
            case .nodes(let list)?: return ret(Int32(list.count))
            default: return ret(-1)
            }

        // ---------- js ----------
        case ("js", "context_create"):
            guard let ctx = JSContext() else { return ret(-2) }
            installBrowserGlobals(ctx)
            return put(.js(ctx))
        case ("js", "context_eval"):
            guard case .js(let ctx)? = value(a[0].i32) else { return ret(-2) }
            return string(evaluate(ctx, str(1, 2), awaitPromise: false))
        case ("js", "context_eval_async"):
            guard case .js(let ctx)? = value(a[0].i32) else { return ret(-2) }
            return string(evaluate(ctx, str(1, 2), awaitPromise: true))
        case ("js", "context_get"):
            guard case .js(let ctx)? = value(a[0].i32) else { return ret(-2) }
            guard let v = ctx.objectForKeyedSubscript(str(1, 2)), !v.isUndefined, !v.isNull else { return ret(-1) }
            return string(v.toString())
        case ("js", _):
            return handleWebView(name, a)

        // ---------- canvas ----------
        case ("canvas", "new_context"):
            guard let canvas = Canvas(width: Int(a[0].double.rounded().clampedInt32), height: Int(a[1].double.rounded().clampedInt32)) else { return ret(-1) }
            return put(.canvas(canvas))
        case ("canvas", "set_transform"):
            guard case .canvas(let c)? = value(a[0].i32) else { return ret(-1) }
            c.translate = CGPoint(x: a[1].double, y: a[2].double)
            c.scale = CGSize(width: a[3].double == 0 ? 1 : a[3].double, height: a[4].double == 0 ? 1 : a[4].double)
            c.rotation = a.count > 5 ? CGFloat(a[5].double) : 0
            return ret(0)
        case ("canvas", "copy_image"):
            guard case .canvas(let c)? = value(a[0].i32), let img = image(a[1].i32) else { return ret(-1) }
            c.draw(img, source: CGRect(x: a[2].double, y: a[3].double, width: a[4].double, height: a[5].double),
                   dest: CGRect(x: a[6].double, y: a[7].double, width: a[8].double, height: a[9].double))
            return ret(0)
        case ("canvas", "draw_image"):
            guard case .canvas(let c)? = value(a[0].i32), let img = image(a[1].i32) else { return ret(-1) }
            c.draw(img, source: nil, dest: CGRect(x: a[2].double, y: a[3].double, width: a[4].double, height: a[5].double))
            return ret(0)
        case ("canvas", "fill"):
            return ret(canvasFill(a))
        case ("canvas", "stroke"):
            return ret(canvasStroke(a))
        case ("canvas", "draw_text"):
            return ret(canvasText(a))
        case ("canvas", "get_image"):
            guard case .canvas(let c)? = value(a[0].i32), let img = c.context.makeImage() else { return ret(-1) }
            return put(.image(img))
        case ("canvas", "new_font"):
            return canvasFont(name: str(0, 1))
        case ("canvas", "system_font"):
            return put(.font(Self.systemFont(weight: Int(a[0].i32))))
        case ("canvas", "load_font"):
            return canvasLoadFont(url: str(0, 1))
        case ("canvas", "new_image"):
            guard let img = Self.cgImage(Data(engine.read(a[0].i32, a[1].i32))) else { return ret(-2) }
            return put(.image(img))
        case ("canvas", "get_image_data"):
            guard let img = image(a[0].i32), let png = Self.png(img) else { return ret(-1) }
            return put(.buffer(png))
        case ("canvas", "get_image_width"):
            return [.f32(Float(image(a[0].i32)?.width ?? 0))]
        case ("canvas", "get_image_height"):
            return [.f32(Float(image(a[0].i32)?.height ?? 0))]

        default:
            print("[\(sourceId)] unimplemented import \(module).\(name)")
            return []
        }
    }

    // MARK: Helpers

    /// Sends requests side by side and waits for all of them. Blocks, as WebAssembly imports must.
    static func perform(_ requests: [Request], minInterval: TimeInterval? = nil, sourceId: String? = nil) {
        let group = DispatchGroup()
        for r in requests {
            group.enter()
            Task.detached {
                await fetch(r, minInterval: minInterval, sourceId: sourceId)
                group.leave()
            }
        }
        group.wait()
    }

    /// Sends one request and stores its answer in it. `image` uses the wider pool meant for pictures.
    static func fetch(_ r: Request, minInterval: TimeInterval? = nil, sourceId: String? = nil, image: Bool = false) async {
        guard let urlString = r.url,
              let url = URL(string: urlString) ?? URL(string: urlString.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? "") else {
            r.failed = true
            return
        }
        if let sourceId { SiteMemory.note(sourceId, url: url) }
        var req = URLRequest(url: url, timeoutInterval: r.timeout)
        req.httpMethod = r.method
        r.headers.forEach { req.setValue($1, forHTTPHeaderField: $0) }
        req.httpBody = r.body
        do {
            let response = try await HTTP.send(req, minInterval: minInterval, image: image)
            r.response = response
            r.failed = false
            if let sourceId {
                RequestLog.shared.add(sourceId, method: r.method, url: urlString, status: response.status,
                                      body: r.body.map { String(decoding: $0.prefix(2048), as: UTF8.self) },
                                      response: RequestLog.excerpt(response.data))
            }
        } catch {
            r.failed = true
            if let sourceId {
                RequestLog.shared.add(sourceId, method: r.method, url: urlString, status: nil, body: nil,
                                      response: nil, error: error.localizedDescription)
            }
        }
    }

    static func decodeText(_ data: Data) -> String {
        String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1) ?? String(decoding: data, as: UTF8.self)
    }

    static func cgImage(_ data: Data) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return UIImage(data: data)?.cgImage }
        // Decoded here and now, not on first use inside the source's own (one at a time) queue.
        let options = [kCGImageSourceShouldCacheImmediately: true] as CFDictionary
        return CGImageSourceCreateImageAtIndex(source, 0, options) ?? UIImage(data: data)?.cgImage
    }

    /// A finished page as a file. JPEG takes a fraction of PNG's time and space, and a scan has nothing to lose.
    static func pageData(_ image: CGImage) -> Data? { encode(image, as: .jpeg, quality: 0.95) ?? png(image) }

    static func png(_ image: CGImage) -> Data? { encode(image, as: .png) }

    private static func encode(_ image: CGImage, as type: UTType, quality: Double = 1) -> Data? {
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data, type.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(dest, image, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return data as Data
    }
}
