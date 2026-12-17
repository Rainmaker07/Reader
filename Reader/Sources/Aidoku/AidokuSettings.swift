import Foundation

/// Registers a source's default preferences, like Aidoku does when it loads a source:
/// the language selection, the base URL and every `default` in `settings.json`.
///
/// Legacy sources read plist values from `aidoku.<id>.<key>`.
/// 2025 sources read postcard-encoded values from `aidoku2.<id>.<key>`.
enum AidokuSettings {
    static func legacyKey(_ sourceId: String, _ key: String) -> String { "aidoku.\(sourceId).\(key)" }
    static func nextKey(_ sourceId: String, _ key: String) -> String { "aidoku2.\(sourceId).\(key)" }

    /// Preferred device languages as two-letter codes.
    static var preferredLanguages: [String] {
        Locale.preferredLanguages.compactMap { Locale(identifier: $0).language.languageCode?.identifier }
    }

    // MARK: Legacy (aidoku-rs 0.2) sources

    static func registerLegacy(sourceId: String, sourceJSON: [String: Any], settingsJSON: Any?) {
        var defaults: [String: Any] = [:]

        // Language selection: device language if supported, else the source's default, else the first.
        if let languages = sourceJSON["languages"] as? [[String: Any]], !languages.isEmpty {
            let preferred = Set(preferredLanguages)
            var selected = languages.filter { preferred.contains($0["code"] as? String ?? "") }
            if selected.isEmpty { selected = languages.filter { $0["default"] as? Bool == true } }
            if selected.isEmpty { selected = [languages[0]] }
            var values = selected.compactMap { ($0["value"] as? String) ?? ($0["code"] as? String) }
            if sourceJSON["languageSelectType"] as? String == "single", let first = values.first { values = [first] }
            defaults[legacyKey(sourceId, "languages")] = values
        }

        walkSettings(settingsJSON) { key, type, value in
            let full = legacyKey(sourceId, key)
            switch type {
            case "switch": defaults[full] = (value as? Bool) ?? false
            case "multi-select", "multi-single-select": defaults[full] = value as? [String] ?? []
            case "stepper": defaults[full] = (value as? NSNumber)?.doubleValue ?? 0
            default:
                if let s = value as? String { defaults[full] = s }
                else if let n = value as? NSNumber { defaults[full] = n }
            }
        }
        UserDefaults.standard.register(defaults: defaults)
    }

    // MARK: 2025 sources

    static func registerNext(sourceId: String, sourceJSON: [String: Any], settingsJSON: Any?) {
        var defaults: [String: Any] = [:]
        let info = sourceJSON["info"] as? [String: Any] ?? [:]
        let config = sourceJSON["config"] as? [String: Any] ?? [:]

        if let languages = info["languages"] as? [String], languages.count > 1 {
            let preferred = Set(preferredLanguages)
            var selected = languages.filter { preferred.contains($0) }
            if selected.isEmpty { selected = [languages[0]] }
            if config["languageSelectType"] as? String == "single" {
                var w = PostcardWriter()
                w.string(selected[0])
                defaults[nextKey(sourceId, "language")] = w.data
            } else {
                var w = PostcardWriter()
                w.stringArray(selected)
                defaults[nextKey(sourceId, "languages")] = w.data
            }
        }

        if let urls = info["urls"] as? [String], let first = urls.first {
            var w = PostcardWriter()
            w.string(first)
            defaults[nextKey(sourceId, "url")] = w.data
        }

        walkSettings(settingsJSON) { key, type, value in
            var w = PostcardWriter()
            switch value {
            case let b as Bool where type == "switch" || type == "toggle":
                w.bool(b)
            case let s as String:
                w.string(s)
            case let list as [String]:
                w.stringArray(list)
            case let n as NSNumber:
                if CFGetTypeID(n) == CFBooleanGetTypeID() {
                    w.bool(n.boolValue)
                } else if CFNumberIsFloatType(n as CFNumber) || type == "stepper" {
                    w.f32(n.floatValue)
                } else {
                    w.i32(n.int32Value)
                }
            default:
                return
            }
            defaults[nextKey(sourceId, key)] = w.data
        }
        UserDefaults.standard.register(defaults: defaults)
    }

    /// Calls `visit(key, type, default)` for every setting item that has a key and a default,
    /// descending into groups and pages.
    private static func walkSettings(_ json: Any?, _ visit: (String, String, Any) -> Void) {
        if let list = json as? [Any] {
            list.forEach { walkSettings($0, visit) }
        } else if let item = json as? [String: Any] {
            let type = item["type"] as? String ?? ""
            if let key = item["key"] as? String, let value = item["default"] {
                visit(key, type, value)
            }
            for nested in ["items", "settings"] {
                if let children = item[nested] { walkSettings(children, visit) }
            }
            if let value = item["value"] as? [String: Any] { walkSettings(value["items"], visit) }
        }
    }
}
