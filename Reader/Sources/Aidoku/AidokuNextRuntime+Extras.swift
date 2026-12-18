import CoreGraphics
import CoreText
import Foundation
import JavaScriptCore
import UIKit

/// Canvas drawing, fonts, JavaScript and web view imports of the 2025 Aidoku source API.
extension AidokuNextRuntime {
    // MARK: Canvas drawing

    /// Reads an encoded block (`[len][cap][postcard…]`) from the module's memory.
    private func block(at pointer: Int32) -> PostcardReader? {
        guard pointer > 0 else { return nil }
        let len = Int(engine.readInt32(pointer))
        guard len >= 8 else { return nil }
        return PostcardReader(Data(engine.read(pointer + 8, Int32(len - 8))))
    }

    /// `Path { ops: Vec<PathOp> }`. PathOp: MoveTo 0, LineTo 1, QuadTo 2, CubicTo 3, Arc 4, Close 5.
    private func readPath(_ pointer: Int32) -> CGPath? {
        guard var r = block(at: pointer), let count = try? r.varint() else { return nil }
        let path = CGMutablePath()
        func point(_ r: inout PostcardReader) throws -> CGPoint {
            let x = try r.f32(), y = try r.f32()
            return CGPoint(x: CGFloat(x), y: CGFloat(y))
        }
        do {
            for _ in 0..<count {
                switch try r.u32() {
                case 0: path.move(to: try point(&r))
                case 1: path.addLine(to: try point(&r))
                case 2:
                    let control = try point(&r), end = try point(&r)
                    path.addQuadCurve(to: end, control: control)
                case 3:
                    let end = try point(&r), c1 = try point(&r), c2 = try point(&r)
                    path.addCurve(to: end, control1: c1, control2: c2)
                case 4:
                    let center = try point(&r)
                    let radius = CGFloat(try r.f32()), start = CGFloat(try r.f32()), sweep = CGFloat(try r.f32())
                    path.addRelativeArc(center: center, radius: radius, startAngle: start, delta: sweep)
                case 5: path.closeSubpath()
                default: return nil
                }
            }
        } catch {
            return nil
        }
        return path
    }

    /// Colors arrive either as 0–1 or 0–255 channel values.
    private static func color(_ r: Double, _ g: Double, _ b: Double, _ a: Double) -> CGColor {
        let scale: CGFloat = (r > 1 || g > 1 || b > 1) ? 255 : 1
        return CGColor(red: CGFloat(r) / scale, green: CGFloat(g) / scale, blue: CGFloat(b) / scale, alpha: CGFloat(a))
    }

    func canvasFill(_ a: [WasmArg]) -> Int32 {
        guard case .canvas(let canvas)? = value(a[0].i32) else { return -1 }
        guard let path = readPath(a[1].i32) else { return -7 }
        let color = Self.color(a[2].double, a[3].double, a[4].double, a[5].double)
        canvas.withTransform { ctx in
            ctx.addPath(path)
            ctx.setFillColor(color)
            ctx.fillPath()
        }
        return 0
    }

    /// `StrokeStyle { color, width, cap, join, miter_limit, dash_array, dash_offset }`.
    func canvasStroke(_ a: [WasmArg]) -> Int32 {
        guard case .canvas(let canvas)? = value(a[0].i32) else { return -1 }
        guard let path = readPath(a[1].i32) else { return -7 }
        guard var r = block(at: a[2].i32) else { return -8 }
        do {
            let red = Double(try r.f32()), green = Double(try r.f32()), blue = Double(try r.f32()), alpha = Double(try r.f32())
            let width = CGFloat(try r.f32())
            let cap = try r.u32(), join = try r.u32()
            let miter = CGFloat(try r.f32())
            let dashes = try r.seq { CGFloat(try $0.f32()) }
            let phase = CGFloat(try r.f32())
            let color = Self.color(red, green, blue, alpha)
            canvas.withTransform { ctx in
                ctx.addPath(path)
                ctx.setStrokeColor(color)
                ctx.setLineWidth(width)
                ctx.setLineCap(cap == 0 ? .round : cap == 1 ? .square : .butt)
                ctx.setLineJoin(join == 0 ? .round : join == 1 ? .bevel : .miter)
                ctx.setMiterLimit(miter)
                ctx.setLineDash(phase: phase, lengths: dashes)
                ctx.strokePath()
            }
            return 0
        } catch {
            return -8
        }
    }

    func canvasText(_ a: [WasmArg]) -> Int32 {
        guard case .canvas(let canvas)? = value(a[0].i32) else { return -1 }
        let text = engine.readString(a[1].i32, a[2].i32)
        guard case .font(let base)? = value(a[6].i32) else { return -10 }
        let size = CGFloat(a[3].double), x = CGFloat(a[4].double), y = CGFloat(a[5].double)
        let color = Self.color(a[7].double, a[8].double, a[9].double, a[10].double)
        let font = CTFontCreateCopyWithAttributes(base, size, nil, nil)
        let attributes: [NSAttributedString.Key: Any] = [
            NSAttributedString.Key(kCTFontAttributeName as String): font,
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): color,
        ]
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: attributes))
        let ascent = CTFontGetAscent(font)
        canvas.withTransform { ctx in
            // The context is flipped (y grows down), so flip the text back upright.
            ctx.textMatrix = CGAffineTransform(scaleX: 1, y: -1)
            ctx.textPosition = CGPoint(x: x, y: y + ascent)
            CTLineDraw(line, ctx)
        }
        return 0
    }

    // MARK: Fonts

    static func systemFont(weight: Int) -> CTFont {
        let weights: [UIFont.Weight] = [.ultraLight, .thin, .light, .regular, .medium, .semibold, .bold, .heavy, .black]
        let uiFont = UIFont.systemFont(ofSize: 12, weight: weights.indices.contains(weight) ? weights[weight] : .regular)
        return CTFontCreateWithFontDescriptor(uiFont.fontDescriptor as CTFontDescriptor, 12, nil)
    }

    func canvasFont(name: String) -> [WasmArg] {
        let known = UIFont(name: name, size: 12) != nil
            || !UIFont.fontNames(forFamilyName: name).isEmpty
        guard known else { return [.i32(-10)] }
        return [.i32(store(.font(CTFontCreateWithName(name as CFString, 12, nil))))]
    }

    func canvasLoadFont(url: String) -> [WasmArg] {
        guard let url = URL(string: url), case .success(let response) = HTTP.sendBlocking(URLRequest(url: url)),
              (200..<300).contains(response.status),
              let descriptor = CTFontManagerCreateFontDescriptorFromData(response.data as CFData) else { return [.i32(-11)] }
        return [.i32(store(.font(CTFontCreateWithFontDescriptor(descriptor, 12, nil))))]
    }

    // MARK: JavaScript

    /// Evaluates a script and returns its result as text. With `awaitPromise`, a returned promise is
    /// followed (as far as it can settle without timers).
    func evaluate(_ context: JSContext, _ script: String, awaitPromise: Bool) -> String? {
        context.exception = nil
        let result = context.evaluateScript(script)
        if let exception = context.exception {
            lastJSError = exception.toString()
            context.exception = nil
            return nil
        }
        var value: JSValue? = result
        if awaitPromise, let result, result.isObject, let then = result.forProperty("then"), then.isObject {
            var settled: JSValue?
            var failure: String?
            let ok: @convention(block) (JSValue?) -> Void = { settled = $0 }
            let bad: @convention(block) (JSValue?) -> Void = { failure = $0?.toString() ?? "rejected" }
            _ = result.invokeMethod("then", withArguments: [
                JSValue(object: ok, in: context) as Any, JSValue(object: bad, in: context) as Any,
            ])
            if let failure {
                lastJSError = failure
                return nil
            }
            value = settled
        }
        // A script that ends in nothing is not an error: sources often call `eval` only for its side effects.
        guard let value, !value.isUndefined, !value.isNull else { return "" }
        if value.isObject, !value.isString,
           let json = context.objectForKeyedSubscript("JSON")?.invokeMethod("stringify", withArguments: [value]),
           json.isString {
            return json.toString()
        }
        return value.toString()
    }

    /// Gives a bare JavaScriptCore context the few browser globals scripts commonly assume.
    func installBrowserGlobals(_ context: JSContext) {
        context.exceptionHandler = { [weak self] ctx, exception in
            ctx?.exception = exception
            self?.lastJSError = exception?.toString()
        }
        _ = context.evaluateScript("""
        (function (g) {
          if (!g.console) { g.console = { log() {}, info() {}, warn() {}, error() {}, debug() {} }; }
          if (!g.window) g.window = g;
          if (!g.self) g.self = g;
          if (!g.globalThis) g.globalThis = g;
          var chars = 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/=';
          if (!g.btoa) g.btoa = function (input) {
            var str = String(input), out = '';
            for (var block = 0, charCode, i = 0, map = chars;
                 str.charAt(i | 0) || (map = '=', i % 1);
                 out += map.charAt(63 & block >> 8 - i % 1 * 8)) {
              charCode = str.charCodeAt(i += 3 / 4);
              if (charCode > 0xFF) throw new Error('InvalidCharacterError');
              block = block << 8 | charCode;
            }
            return out;
          };
          if (!g.atob) g.atob = function (input) {
            var str = String(input).replace(/=+$/, ''), out = '';
            if (str.length % 4 == 1) throw new Error('InvalidCharacterError');
            for (var bc = 0, bs = 0, buffer, i = 0; buffer = str.charAt(i++);
                 ~buffer && (bs = bc % 4 ? bs * 64 + buffer : buffer, bc++ % 4)
                   ? out += String.fromCharCode(255 & bs >> (-2 * bc & 6)) : 0) {
              buffer = chars.indexOf(buffer);
            }
            return out;
          };
          // No event loop here: timers run their callback straight away.
          if (!g.setTimeout) g.setTimeout = function (fn) { if (typeof fn === 'function') fn(); return 0; };
          if (!g.clearTimeout) g.clearTimeout = function () {};
          if (!g.setInterval) g.setInterval = function () { return 0; };
          if (!g.clearInterval) g.clearInterval = function () {};
        })(this);
        """)
    }

    // MARK: Web views

    /// `js.webview_*` imports. Errors follow `JsError`: -1 missing result, -2 invalid context, -5 invalid request.
    func handleWebView(_ name: String, _ a: [WasmArg]) -> [WasmArg] {
        func ret(_ v: Int32) -> [WasmArg] { [.i32(v)] }
        func text(_ pointer: Int, _ length: Int) -> String { engine.readString(a[pointer].i32, a[length].i32) }
        func webView() -> HeadlessWebView? {
            if case .webview(let view)? = value(a[0].i32) { return view }
            return nil
        }
        func stringResult(_ text: String?) -> [WasmArg] {
            guard let text else { return ret(-1) }
            return ret(store(.buffer(Data(text.utf8))))
        }

        switch name {
        case "webview_create":
            guard let view = MainBridge.run(HeadlessWebView?.none, { HeadlessWebView() }) else { return ret(-2) }
            return ret(store(.webview(view)))
        case "webview_set_rule_list":
            guard let view = webView() else { return ret(-2) }
            let json = text(1, 2)
            return ret(MainBridge.run(false) { await view.setRuleList(json) } ? 0 : -6)
        case "webview_load":
            guard let view = webView() else { return ret(-2) }
            guard let request = request(a[1].i32), let urlString = request.url, let url = URL(string: urlString) else { return ret(-5) }
            var urlRequest = URLRequest(url: url, timeoutInterval: request.timeout)
            urlRequest.httpMethod = request.method
            request.headers.forEach { urlRequest.setValue($1, forHTTPHeaderField: $0) }
            urlRequest.httpBody = request.body
            let final = urlRequest
            _ = MainBridge.run(true) { view.load(final); return true }
            return ret(0)
        case "webview_load_html":
            guard let view = webView() else { return ret(-2) }
            let html = text(1, 2)
            let base = a[4].i32 > 0 ? URL(string: text(3, 4)) : nil
            _ = MainBridge.run(true) { view.loadHTML(html, baseURL: base); return true }
            return ret(0)
        case "webview_wait_for_load":
            guard let view = webView() else { return ret(-2) }
            _ = MainBridge.run(true) { await view.waitForLoad(); return true }
            return ret(0)
        case "webview_eval":
            guard let view = webView() else { return ret(-2) }
            let script = text(1, 2)
            return stringResult(MainBridge.run(String?.none) { await view.evaluate(script) })
        case "webview_eval_async":
            guard let view = webView() else { return ret(-2) }
            let script = text(1, 2)
            return stringResult(MainBridge.run(String?.none) { await view.evaluateAsync(script) })
        case "webview_add_user_script":
            guard let view = webView() else { return ret(-2) }
            let source = text(1, 2)
            let atEnd = a[3].i32 != 0, mainOnly = a[4].i32 != 0
            _ = MainBridge.run(true) { view.addUserScript(source, atDocumentEnd: atEnd, mainFrameOnly: mainOnly); return true }
            return ret(0)
        case "webview_get_cookies":
            guard let view = webView() else { return ret(-2) }
            let cookies = MainBridge.run([HTTPCookie]()) { await view.cookies() }
            return ret(store { w in
                w.seq(cookies) { w, c in
                    w.string(c.name)
                    w.string(c.value)
                    w.option(c.expiresDate.map { Int64($0.timeIntervalSince1970) }) { $0.i64($1) }
                    w.string(c.domain)
                    w.string(c.path)
                    w.bool(c.isSecure)
                    w.bool(c.isHTTPOnly)
                }
            })
        case "webview_delete_cookie":
            guard let view = webView() else { return ret(-2) }
            let all = a[2].i32 == -1
            let cookieName = all ? "" : text(1, 2), cookieValue = text(3, 4), domain = text(5, 6)
            _ = MainBridge.run(true) {
                await view.deleteCookies(all: all, name: cookieName, value: cookieValue, domain: domain)
                return true
            }
            return ret(0)
        default:
            print("[\(sourceId)] unimplemented import js.\(name)")
            return ret(-4)
        }
    }
}
