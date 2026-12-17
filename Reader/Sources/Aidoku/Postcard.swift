import Foundation

/// Minimal implementation of the `postcard` wire format (serde), used by Aidoku's 2025 source API.
/// - integers (u16+/i16+): LEB128 varints, signed values zig-zag encoded
/// - u8/i8/bool: one byte; f32/f64: little-endian IEEE-754
/// - strings/byte arrays/sequences/maps: varint length prefix
/// - Option: 0 = None, 1 = Some(value); enums: varint variant index then payload
struct PostcardWriter {
    private(set) var data = Data()

    mutating func u8(_ v: UInt8) { data.append(v) }
    mutating func bool(_ v: Bool) { data.append(v ? 1 : 0) }

    mutating func varint(_ v: UInt64) {
        var v = v
        repeat {
            var byte = UInt8(v & 0x7F)
            v >>= 7
            if v != 0 { byte |= 0x80 }
            data.append(byte)
        } while v != 0
    }

    mutating func u32(_ v: UInt32) { varint(UInt64(v)) }
    mutating func i32(_ v: Int32) { varint(UInt64(UInt32(bitPattern: (v << 1) ^ (v >> 31)))) }
    mutating func i64(_ v: Int64) { varint(UInt64(bitPattern: (v << 1) ^ (v >> 63))) }

    mutating func f32(_ v: Float) { withUnsafeBytes(of: v.bitPattern.littleEndian) { data.append(contentsOf: $0) } }
    mutating func f64(_ v: Double) { withUnsafeBytes(of: v.bitPattern.littleEndian) { data.append(contentsOf: $0) } }

    mutating func string(_ s: String) {
        let bytes = Array(s.utf8)
        varint(UInt64(bytes.count))
        data.append(contentsOf: bytes)
    }

    mutating func bytes(_ b: Data) {
        varint(UInt64(b.count))
        data.append(b)
    }

    mutating func option<T>(_ v: T?, _ write: (inout PostcardWriter, T) -> Void) {
        if let v {
            u8(1)
            write(&self, v)
        } else {
            u8(0)
        }
    }

    mutating func seq<T>(_ items: [T], _ write: (inout PostcardWriter, T) -> Void) {
        varint(UInt64(items.count))
        for item in items { write(&self, item) }
    }

    mutating func stringArray(_ items: [String]) { seq(items) { $0.string($1) } }

    mutating func stringMap(_ map: [String: String]) {
        varint(UInt64(map.count))
        for (k, v) in map.sorted(by: { $0.key < $1.key }) {
            string(k)
            string(v)
        }
    }
}

struct PostcardReader {
    struct DecodeError: Error {}

    let data: [UInt8]
    var pos = 0

    init(_ data: Data) { self.data = [UInt8](data) }

    var isAtEnd: Bool { pos >= data.count }

    mutating func u8() throws -> UInt8 {
        guard pos < data.count else { throw DecodeError() }
        defer { pos += 1 }
        return data[pos]
    }

    mutating func bool() throws -> Bool { try u8() != 0 }

    mutating func varint() throws -> UInt64 {
        var result: UInt64 = 0
        var shift: UInt64 = 0
        while true {
            let byte = try u8()
            result |= UInt64(byte & 0x7F) << shift
            if byte & 0x80 == 0 { return result }
            shift += 7
            if shift > 63 { throw DecodeError() }
        }
    }

    mutating func u32() throws -> UInt32 { UInt32(truncatingIfNeeded: try varint()) }
    mutating func i32() throws -> Int32 {
        let raw = UInt32(truncatingIfNeeded: try varint())
        return Int32(bitPattern: (raw >> 1) ^ (0 &- (raw & 1)))
    }
    mutating func i64() throws -> Int64 {
        let raw = try varint()
        return Int64(bitPattern: (raw >> 1) ^ (0 &- (raw & 1)))
    }

    mutating func f32() throws -> Float {
        guard pos + 4 <= data.count else { throw DecodeError() }
        var bits: UInt32 = 0
        for i in 0..<4 { bits |= UInt32(data[pos + i]) << (8 * i) }
        pos += 4
        return Float(bitPattern: bits)
    }

    mutating func f64() throws -> Double {
        guard pos + 8 <= data.count else { throw DecodeError() }
        var bits: UInt64 = 0
        for i in 0..<8 { bits |= UInt64(data[pos + i]) << (8 * i) }
        pos += 8
        return Double(bitPattern: bits)
    }

    mutating func string() throws -> String {
        let len = Int(try varint())
        guard len >= 0, pos + len <= data.count else { throw DecodeError() }
        defer { pos += len }
        return String(decoding: data[pos..<pos + len], as: UTF8.self)
    }

    mutating func option<T>(_ read: (inout PostcardReader) throws -> T) throws -> T? {
        try u8() == 0 ? nil : read(&self)
    }

    mutating func seq<T>(_ read: (inout PostcardReader) throws -> T) throws -> [T] {
        let count = Int(try varint())
        guard count >= 0, count <= data.count else { throw DecodeError() }
        var items: [T] = []
        items.reserveCapacity(count)
        for _ in 0..<count { items.append(try read(&self)) }
        return items
    }

    mutating func stringArray() throws -> [String] { try seq { try $0.string() } }

    mutating func stringMap() throws -> [String: String] {
        let count = Int(try varint())
        guard count >= 0, count <= data.count else { throw DecodeError() }
        var map: [String: String] = [:]
        for _ in 0..<count {
            let k = try string()
            map[k] = try string()
        }
        return map
    }
}

// MARK: - Aidoku 2025 data model (mirrors aidoku-rs `structs`, field order matters)

enum AidokuNext {
    struct Manga {
        var key: String
        var title: String
        var cover: String?
        var artists: [String]?
        var authors: [String]?
        var description: String?
        var url: String?
        var tags: [String]?
        var status: UInt32 = 0          // Unknown, Ongoing, Completed, Cancelled, Hiatus
        var contentRating: UInt32 = 0   // Unknown, Safe, Suggestive, NSFW
        var viewer: UInt32 = 0          // Unknown, LeftToRight, RightToLeft, Vertical, Webtoon
        var updateStrategy: UInt32 = 0
        var nextUpdateTime: Int64?
        var chapters: [Chapter]?

        func encode(_ w: inout PostcardWriter) {
            w.string(key)
            w.string(title)
            w.option(cover) { $0.string($1) }
            w.option(artists) { $0.stringArray($1) }
            w.option(authors) { $0.stringArray($1) }
            w.option(description) { $0.string($1) }
            w.option(url) { $0.string($1) }
            w.option(tags) { $0.stringArray($1) }
            w.u32(status)
            w.u32(contentRating)
            w.u32(viewer)
            w.u32(updateStrategy)
            w.option(nextUpdateTime) { $0.i64($1) }
            w.option(chapters) { w, list in w.seq(list) { $1.encode(&$0) } }
        }

        static func decode(_ r: inout PostcardReader) throws -> Manga {
            Manga(
                key: try r.string(),
                title: try r.string(),
                cover: try r.option { try $0.string() },
                artists: try r.option { try $0.stringArray() },
                authors: try r.option { try $0.stringArray() },
                description: try r.option { try $0.string() },
                url: try r.option { try $0.string() },
                tags: try r.option { try $0.stringArray() },
                status: try r.u32(),
                contentRating: try r.u32(),
                viewer: try r.u32(),
                updateStrategy: try r.u32(),
                nextUpdateTime: try r.option { try $0.i64() },
                chapters: try r.option { try $0.seq { try Chapter.decode(&$0) } })
        }
    }

    struct Chapter {
        var key: String
        var title: String?
        var chapterNumber: Float?
        var volumeNumber: Float?
        var dateUploaded: Int64?
        var scanlators: [String]?
        var url: String?
        var language: String?
        var thumbnail: String?
        var locked = false

        func encode(_ w: inout PostcardWriter) {
            w.string(key)
            w.option(title) { $0.string($1) }
            w.option(chapterNumber) { $0.f32($1) }
            w.option(volumeNumber) { $0.f32($1) }
            w.option(dateUploaded) { $0.i64($1) }
            w.option(scanlators) { $0.stringArray($1) }
            w.option(url) { $0.string($1) }
            w.option(language) { $0.string($1) }
            w.option(thumbnail) { $0.string($1) }
            w.bool(locked)
        }

        static func decode(_ r: inout PostcardReader) throws -> Chapter {
            Chapter(
                key: try r.string(),
                title: try r.option { try $0.string() },
                chapterNumber: try r.option { try $0.f32() },
                volumeNumber: try r.option { try $0.f32() },
                dateUploaded: try r.option { try $0.i64() },
                scanlators: try r.option { try $0.stringArray() },
                url: try r.option { try $0.string() },
                language: try r.option { try $0.string() },
                thumbnail: try r.option { try $0.string() },
                locked: try r.bool())
        }
    }

    enum PageContent {
        case url(String, [String: String]?)
        case text(String)
        case image(Int32)
        case zip(String, String)
    }

    struct Page {
        var content: PageContent
        var thumbnail: String?
        var hasDescription: Bool
        var description: String?

        static func decode(_ r: inout PostcardReader) throws -> Page {
            let content: PageContent
            switch try r.u32() {
            case 0: content = .url(try r.string(), try r.option { try $0.stringMap() })
            case 1: content = .text(try r.string())
            case 2: content = .image(try r.i32())
            case 3: content = .zip(try r.string(), try r.string())
            default: throw PostcardReader.DecodeError()
            }
            return Page(content: content, thumbnail: try r.option { try $0.string() },
                        hasDescription: try r.bool(), description: try r.option { try $0.string() })
        }
    }

    struct MangaPageResult {
        var entries: [Manga]
        var hasNextPage: Bool

        static func decode(_ r: inout PostcardReader) throws -> MangaPageResult {
            MangaPageResult(entries: try r.seq { try Manga.decode(&$0) }, hasNextPage: try r.bool())
        }
    }

    struct Listing {
        var id: String
        var name: String
        var kind: UInt32 = 0

        func encode(_ w: inout PostcardWriter) {
            w.string(id)
            w.string(name)
            w.u32(kind)
        }

        static func decode(_ r: inout PostcardReader) throws -> Listing {
            Listing(id: try r.string(), name: try r.string(), kind: try r.u32())
        }
    }
}
