import Foundation
import WasmKit

/// Value passed between the host and a WebAssembly module, independent of the engine library.
enum WasmArg {
    case i32(Int32), i64(Int64), f32(Float), f64(Double)

    var i32: Int32 {
        switch self {
        case .i32(let v): v
        case .i64(let v): Int32(truncatingIfNeeded: v)
        case .f32(let v): Double(v).clampedInt32
        case .f64(let v): v.clampedInt32
        }
    }
    var int: Int { Int(i32) }
    var i64: Int64 {
        switch self {
        case .i32(let v): Int64(v)
        case .i64(let v): v
        case .f32(let v): Double(v).clampedInt64
        case .f64(let v): v.clampedInt64
        }
    }
    var double: Double {
        switch self {
        case .i32(let v): Double(v)
        case .i64(let v): Double(v)
        case .f32(let v): Double(v)
        case .f64(let v): v
        }
    }

    static func zero(_ type: WasmBinary.ValType) -> WasmArg {
        switch type {
        case .i64: .i64(0)
        case .f32: .f32(0)
        case .f64: .f64(0)
        default: .i32(0)
        }
    }

    /// Coerces a host-produced value to the type the module declared.
    func coerced(to type: WasmBinary.ValType) -> WasmArg {
        switch type {
        case .i64: .i64(i64)
        case .f32: .f32(Float(double))
        case .f64: .f64(double)
        default: .i32(i32)
        }
    }

    fileprivate var value: Value {
        switch self {
        case .i32(let v): .i32(UInt32(bitPattern: v))
        case .i64(let v): .i64(UInt64(bitPattern: v))
        case .f32(let v): .f32(v.bitPattern)
        case .f64(let v): .f64(v.bitPattern)
        }
    }

    fileprivate init(_ value: Value) {
        switch value {
        case .i32(let v): self = .i32(Int32(bitPattern: v))
        case .i64(let v): self = .i64(Int64(bitPattern: v))
        case .f32(let v): self = .f32(Float(bitPattern: v))
        case .f64(let v): self = .f64(Double(bitPattern: v))
        default: self = .i32(0)
        }
    }
}

/// Thin wrapper around WasmKit (a pure-Swift interpreter; iOS does not allow JIT).
final class WasmEngine {
    typealias HostFunction = (_ module: String, _ name: String, _ args: [WasmArg]) throws -> [WasmArg]

    let binary: WasmBinary
    private let store: Store
    private let instance: Instance
    private var memory: Memory?

    init(bytes: [UInt8], host: @escaping HostFunction) throws {
        binary = try WasmBinary(bytes)
        let module = try parseWasm(bytes: bytes)
        let engine = Engine()
        store = Store(engine: engine)
        var imports = Imports()
        for imp in binary.functionImports {
            let params = imp.type.params.map(Self.valueType)
            let results = imp.type.results.map(Self.valueType)
            let resultTypes = imp.type.results
            let moduleName = imp.module, name = imp.name
            let function = Function(store: store, parameters: params, results: results) { _, args in
                let out = try host(moduleName, name, args.map(WasmArg.init))
                return resultTypes.enumerated().map { index, type in
                    (index < out.count ? out[index].coerced(to: type) : WasmArg.zero(type)).value
                }
            }
            imports.define(module: moduleName, name: name, function)
        }
        instance = try module.instantiate(store: store, imports: imports)
        memory = instance.exports[memory: "memory"]
    }

    func hasExport(_ name: String) -> Bool { binary.exports[name] != nil }

    func call(_ name: String, _ args: [WasmArg]) throws -> [WasmArg] {
        guard let function = instance.exports[function: name], let type = binary.exports[name] else {
            throw SourceError("Source does not implement \(name)")
        }
        let coerced = type.params.enumerated().map { index, t in
            (index < args.count ? args[index] : WasmArg.zero(t)).coerced(to: t).value
        }
        return try function.invoke(coerced).map(WasmArg.init)
    }

    // MARK: Memory

    func read(_ pointer: Int32, _ length: Int32) -> [UInt8] {
        guard let memory, length > 0, pointer >= 0 else { return [] }
        return (try? memory.withUnsafeMutableBufferPointer(offset: UInt(pointer), count: Int(length)) { Array($0) }) ?? []
    }

    /// Sources pass text with nearly every call, so it is read in place instead of through a copy.
    func readString(_ pointer: Int32, _ length: Int32) -> String {
        guard let memory, length > 0, pointer >= 0 else { return "" }
        return (try? memory.withUnsafeMutableBufferPointer(offset: UInt(pointer), count: Int(length)) {
            String(decoding: $0, as: UTF8.self)
        }) ?? ""
    }

    func readInt32(_ pointer: Int32) -> Int32 {
        guard let memory, pointer >= 0 else { return 0 }
        return (try? memory.withUnsafeMutableBufferPointer(offset: UInt(pointer), count: 4) {
            Int32(littleEndian: $0.loadUnaligned(as: Int32.self))
        }) ?? 0
    }

    func write(_ bytes: some Collection<UInt8>, to pointer: Int32) {
        guard let memory, !bytes.isEmpty, pointer >= 0 else { return }
        _ = try? memory.withUnsafeMutableBufferPointer(offset: UInt(pointer), count: bytes.count) { buffer in
            buffer.copyBytes(from: bytes)
        }
    }

    private static func valueType(_ t: WasmBinary.ValType) -> ValueType {
        switch t {
        case .i32: .i32
        case .i64: .i64
        case .f32: .f32
        case .f64: .f64
        default: .i32
        }
    }
}
