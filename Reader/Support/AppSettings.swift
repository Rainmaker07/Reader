import Foundation

/// The app's own settings that go into a backup. App Lock, encryption and what extensions saved (which can hold
/// logins) are left out, and so are notifications, which need this device's permission.
enum AppSettings {
    enum Value: Codable, Equatable {
        case bool(Bool), number(Double), text(String)

        init(from decoder: Decoder) throws {
            let box = try decoder.singleValueContainer()
            if let bool = try? box.decode(Bool.self) { self = .bool(bool) }
            else if let number = try? box.decode(Double.self) { self = .number(number) }
            else { self = .text(try box.decode(String.self)) }
        }

        func encode(to encoder: Encoder) throws {
            var box = encoder.singleValueContainer()
            switch self {
            case .bool(let value): try box.encode(value)
            case .number(let value): try box.encode(value)
            case .text(let value): try box.encode(value)
            }
        }
    }

    enum Kind { case bool, number, text }

    static let keys: [String: Kind] = [
        "reader.mode": .text, "reader.useSourceMode": .bool, "reader.keepAwake": .bool, "reader.pullToNext": .bool,
        "reader.followFavorites": .bool, "reader.dimming": .number, "reader.cropBorders": .bool,
        "reader.scrollSpeed": .number, "reader.stripTaps": .bool,
        "library.sort": .text, "library.unreadOnly": .bool, "library.autoRefresh": .bool, "library.autoAddLocal": .bool,
        "library.layout": .text, "library.showContinue": .bool, "library.hideAdult": .bool, "content.showAdult": .bool,
        "favorites.grouping": .text, "search.openKeyboard": .bool, "network.rateLimit": .text, "covers.quality": .text,
        "downloads.deleteAfterRead": .bool, "downloads.auto": .bool, "downloads.autoWifiOnly": .bool,
    ]

    /// Only what was changed: a setting left alone follows the app's default, also a later one.
    static func snapshot(_ defaults: UserDefaults = .standard) -> [String: Value] {
        var result: [String: Value] = [:]
        for (key, kind) in keys where defaults.object(forKey: key) != nil {
            switch kind {
            case .bool: result[key] = .bool(defaults.bool(forKey: key))
            case .number: result[key] = .number(defaults.double(forKey: key))
            case .text: if let text = defaults.string(forKey: key) { result[key] = .text(text) }
            }
        }
        return result
    }

    /// Returns how many were set. Unknown names, from a newer version or a changed file, are skipped.
    @discardableResult
    static func apply(_ settings: [String: Value], to defaults: UserDefaults = .standard) -> Int {
        var count = 0
        for (key, value) in settings {
            switch (keys[key], value) {
            case (.bool, .bool(let bool)): defaults.set(bool, forKey: key)
            case (.number, .number(let number)): defaults.set(number, forKey: key)
            case (.text, .text(let text)): defaults.set(text, forKey: key)
            default: continue
            }
            count += 1
        }
        return count
    }
}
