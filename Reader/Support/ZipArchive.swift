import Foundation
import Compression

/// Minimal read-only ZIP reader for CBZ files (stored + deflate entries).
final class ZipArchive: @unchecked Sendable {
    struct Entry: Sendable {
        let path: String
        let method: UInt16
        let compressedSize: Int
        let uncompressedSize: Int
        let localHeaderOffset: Int
    }

    let url: URL
    private let data: Data
    private(set) var entries: [Entry] = []
    private var positions: [String: Int] = [:]

    init(url: URL) throws {
        self.url = url
        data = try Data(contentsOf: url, options: .alwaysMapped)
        try readCentralDirectory()
    }

    private func u16(_ o: Int) -> Int { Int(data[data.startIndex + o]) | Int(data[data.startIndex + o + 1]) << 8 }
    private func u32(_ o: Int) -> Int { u16(o) | u16(o + 2) << 16 }

    private func readCentralDirectory() throws {
        let count = data.count
        guard count >= 22 else { throw SourceError("Not a zip archive") }
        var eocd = -1
        var i = count - 22
        let floor = max(0, count - 22 - 65_535)
        while i >= floor {
            if u32(i) == 0x0605_4b50 { eocd = i; break }
            i -= 1
        }
        guard eocd >= 0 else { throw SourceError("Zip directory not found") }
        let total = u16(eocd + 10)
        var offset = u32(eocd + 16)
        var result: [Entry] = []
        for _ in 0..<total {
            guard offset + 46 <= count, u32(offset) == 0x0201_4b50 else { break }
            let method = UInt16(u16(offset + 10))
            let csize = u32(offset + 20)
            let usize = u32(offset + 24)
            let nameLen = u16(offset + 28)
            let extraLen = u16(offset + 30)
            let commentLen = u16(offset + 32)
            let local = u32(offset + 42)
            guard offset + 46 + nameLen <= count else { break }
            let nameData = data.subdata(in: data.startIndex + offset + 46 ..< data.startIndex + offset + 46 + nameLen)
            let name = String(data: nameData, encoding: .utf8) ?? String(decoding: nameData, as: UTF8.self)
            result.append(Entry(path: name, method: method, compressedSize: csize, uncompressedSize: usize, localHeaderOffset: local))
            offset += 46 + nameLen + extraLen + commentLen
        }
        entries = result
        positions = Dictionary(result.enumerated().map { ($1.path, $0) }, uniquingKeysWith: { first, _ in first })
    }

    /// Image entries in natural reading order.
    var imageEntries: [Entry] {
        entries
            .filter { !$0.path.hasSuffix("/") && !$0.path.contains("__MACOSX") && ZipArchive.isImage($0.path) }
            .sorted { $0.path.localizedStandardCompare($1.path) == .orderedAscending }
    }

    func entry(named path: String) -> Entry? { positions[path].map { entries[$0] } }

    func extract(_ entry: Entry) throws -> Data {
        let o = entry.localHeaderOffset
        // Sizes come from the file itself, so a damaged archive must not send us past its end.
        guard o + 30 <= data.count, u32(o) == 0x0403_4b50 else { throw SourceError("Bad zip entry header") }
        let start = o + 30 + u16(o + 26) + u16(o + 28)
        guard start + entry.compressedSize <= data.count else { throw SourceError("The archive is damaged or incomplete") }
        let raw = data.subdata(in: data.startIndex + start ..< data.startIndex + start + entry.compressedSize)
        switch entry.method {
        case 0: return raw
        case 8: return try ZipArchive.inflate(raw, expectedSize: entry.uncompressedSize)
        default: throw SourceError("Unsupported zip compression (\(entry.method))")
        }
    }

    static func inflate(_ input: Data, expectedSize: Int) throws -> Data {
        guard !input.isEmpty, expectedSize <= 512 << 20 else { throw SourceError("Could not decompress page") }
        let capacity = max(expectedSize, 64)
        var output = Data(count: capacity)
        let written = output.withUnsafeMutableBytes { dst in
            input.withUnsafeBytes { src in
                compression_decode_buffer(
                    dst.bindMemory(to: UInt8.self).baseAddress!, capacity,
                    src.bindMemory(to: UInt8.self).baseAddress!, input.count,
                    nil, COMPRESSION_ZLIB)
            }
        }
        guard written > 0 else { throw SourceError("Could not decompress page") }
        output.count = written
        return output
    }

    static let imageExtensions: Set<String> = ["jpg", "jpeg", "png", "webp", "gif", "avif", "heic", "bmp", "jxl"]
    static func isImage(_ path: String) -> Bool {
        imageExtensions.contains((path as NSString).pathExtension.lowercased())
    }
}
