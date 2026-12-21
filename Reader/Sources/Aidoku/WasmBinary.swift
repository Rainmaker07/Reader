import Foundation

/// Reads just enough of a WebAssembly binary to learn its imported and exported function signatures.
/// The host uses this to build import functions whose types always match what the module declares.
struct WasmBinary {
    enum ValType: UInt8 { case i32 = 0x7F, i64 = 0x7E, f32 = 0x7D, f64 = 0x7C, v128 = 0x7B, funcref = 0x70, externref = 0x6F }

    struct FuncType { var params: [ValType]; var results: [ValType] }
    struct Import { var module: String; var name: String; var type: FuncType }

    private(set) var types: [FuncType] = []
    private(set) var functionImports: [Import] = []
    private(set) var exports: [String: FuncType] = [:]

    init(_ bytes: [UInt8]) throws {
        var r = Reader(bytes: bytes)
        guard bytes.count >= 8, Array(bytes[0..<4]) == [0x00, 0x61, 0x73, 0x6D] else { throw SourceError("Not a WebAssembly module") }
        r.pos = 8
        var definedFuncTypes: [Int] = []
        var exportList: [(String, Int)] = []
        while r.pos < bytes.count {
            let id = try r.byte()
            guard let size = Int(exactly: try r.uleb()), size <= bytes.count - r.pos else { throw SourceError("Bad section size") }
            let end = r.pos + size
            switch id {
            case 1:
                for _ in 0..<(try r.uleb()) {
                    guard try r.byte() == 0x60 else { throw SourceError("Bad function type") }
                    let params = try (0..<(try r.uleb())).map { _ in try r.valType() }
                    let results = try (0..<(try r.uleb())).map { _ in try r.valType() }
                    types.append(FuncType(params: params, results: results))
                }
            case 2:
                for _ in 0..<(try r.uleb()) {
                    let module = try r.name(), name = try r.name()
                    switch try r.byte() {
                    case 0:
                        let idx = Int(truncatingIfNeeded: try r.uleb())
                        guard types.indices.contains(idx) else { throw SourceError("Bad import type index") }
                        functionImports.append(Import(module: module, name: name, type: types[idx]))
                    case 1: _ = try r.byte(); try r.limits()
                    case 2: try r.limits()
                    case 3: _ = try r.byte(); _ = try r.byte()
                    default: throw SourceError("Unknown import kind")
                    }
                }
            case 3:
                for _ in 0..<(try r.uleb()) { definedFuncTypes.append(Int(truncatingIfNeeded: try r.uleb())) }
            case 7:
                for _ in 0..<(try r.uleb()) {
                    let name = try r.name()
                    let kind = try r.byte()
                    let idx = Int(truncatingIfNeeded: try r.uleb())
                    if kind == 0 { exportList.append((name, idx)) }
                }
            default:
                break
            }
            r.pos = end
        }
        for (name, index) in exportList {
            if index < 0 { continue }
            if index < functionImports.count {
                exports[name] = functionImports[index].type
            } else {
                let local = index - functionImports.count
                if local < definedFuncTypes.count, types.indices.contains(definedFuncTypes[local]) {
                    exports[name] = types[definedFuncTypes[local]]
                }
            }
        }
    }

    private struct Reader {
        let bytes: [UInt8]
        var pos = 0

        mutating func byte() throws -> UInt8 {
            guard pos < bytes.count else { throw SourceError("Unexpected end of module") }
            defer { pos += 1 }
            return bytes[pos]
        }

        mutating func uleb() throws -> UInt64 {
            var result: UInt64 = 0, shift: UInt64 = 0
            while true {
                let b = try byte()
                result |= UInt64(b & 0x7F) << shift
                if b & 0x80 == 0 { return result }
                shift += 7
                if shift > 63 { throw SourceError("LEB128 overflow") }
            }
        }

        mutating func name() throws -> String {
            guard let len = Int(exactly: try uleb()), len <= bytes.count - pos else { throw SourceError("Bad name") }
            defer { pos += len }
            return String(decoding: bytes[pos..<pos + len], as: UTF8.self)
        }

        mutating func valType() throws -> ValType {
            let b = try byte()
            guard let t = ValType(rawValue: b) else { throw SourceError("Unknown value type 0x\(String(b, radix: 16))") }
            return t
        }

        mutating func limits() throws {
            let flag = try byte()
            _ = try uleb()
            if flag & 1 != 0 { _ = try uleb() }
        }
    }
}
