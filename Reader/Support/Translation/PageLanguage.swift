import Foundation

/// The languages pages can be translated from, into English.
enum PageLanguage: String, CaseIterable, Identifiable, Codable, Sendable {
    case korean = "ko", japanese = "ja", chinese = "zh-Hans", traditionalChinese = "zh-Hant"

    var id: String { rawValue }

    var label: String {
        switch self {
        case .korean: "Korean"
        case .japanese: "Japanese"
        case .chinese: "Chinese (Simplified)"
        case .traditionalChinese: "Chinese (Traditional)"
        }
    }

    /// For Apple's text recognition, the likeliest first.
    var recognition: [String] {
        switch self {
        case .korean: ["ko-KR", "en-US"]
        case .japanese: ["ja-JP", "en-US"]
        case .chinese: ["zh-Hans", "zh-Hant", "en-US"]
        case .traditionalChinese: ["zh-Hant", "zh-Hans", "en-US"]
        }
    }

    /// Between two lines of one bubble. Japanese and Chinese don't write spaces.
    var separator: String { self == .korean ? " " : "" }

    /// Whether a text has any of this language's writing in it. Signs and page numbers have none.
    func isWritten(in text: String) -> Bool {
        text.unicodeScalars.contains { scalar in
            switch self {
            case .korean: (0xAC00...0xD7A3).contains(scalar.value)
            case .japanese: (0x3041...0x30FA).contains(scalar.value) || Self.isIdeograph(scalar)
            case .chinese, .traditionalChinese: Self.isIdeograph(scalar)
            }
        }
    }

    private static func isIdeograph(_ scalar: Unicode.Scalar) -> Bool {
        (0x4E00...0x9FFF).contains(scalar.value) || (0x3400...0x4DBF).contains(scalar.value)
    }

    /// From a language code of a chapter or a source, such as "ja", "zh-hk" or "ko-KR".
    init?(code: String?) {
        let parts = (code ?? "").lowercased().split(whereSeparator: { $0 == "-" || $0 == "_" })
        switch parts.first {
        case "ko", "kr": self = .korean
        case "ja", "jp": self = .japanese
        case "zh", "cn": self = parts.dropFirst().contains(where: { ["hk", "tw", "hant", "mo"].contains($0) }) ? .traditionalChinese : .chinese
        default: return nil
        }
    }

    /// What a chapter is probably written in, or nil when nothing says so.
    static func guess(chapter: Chapter, source: String?, tags: [String]) -> PageLanguage? {
        if let known = PageLanguage(code: chapter.language) ?? PageLanguage(code: source) { return known }
        func has(_ word: String) -> Bool { tags.contains { $0.localizedCaseInsensitiveContains(word) } }
        if has("manhwa") { return .korean }
        if has("manhua") { return .chinese }
        return nil
    }
}
