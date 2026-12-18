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

        walkSettings(settingsJSON) { key, type, value, _ in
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

        walkSettings(settingsJSON) { key, type, value, item in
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
                } else if type == "stepper" ? !Self.isIntegralStepper(item) : CFNumberIsFloatType(n as CFNumber) {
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
    private static func walkSettings(_ json: Any?, _ visit: (String, String, Any, [String: Any]) -> Void) {
        if let list = json as? [Any] {
            list.forEach { walkSettings($0, visit) }
        } else if let item = json as? [String: Any] {
            let type = item["type"] as? String ?? ""
            if let key = item["key"] as? String, let value = item["default"] {
                visit(key, type, value, item)
            }
            for nested in ["items", "settings"] {
                if let children = item[nested] { walkSettings(children, visit) }
            }
            if let value = item["value"] as? [String: Any] { walkSettings(value["items"], visit) }
        }
    }

    /// Steppers with whole-number limits and steps are stored as integers, others as 32-bit floats.
    static func isIntegralStepper(_ item: [String: Any]) -> Bool {
        ["minimumValue", "maximumValue", "stepValue", "default"].allSatisfy { key in
            guard let n = item[key] as? NSNumber else { return true }
            return n.doubleValue == n.doubleValue.rounded()
        }
    }

    // MARK: Settings screen

    private static func languageTitle(_ code: String) -> String {
        Locale.current.localizedString(forLanguageCode: code)?.capitalized ?? code
    }

    /// Items for a legacy source: language selection plus `settings.json`.
    static func legacyItems(sourceJSON: [String: Any], settingsJSON: Any?) -> [SettingItem] {
        var items: [SettingItem] = []
        if let languages = sourceJSON["languages"] as? [[String: Any]], languages.count > 1 {
            let values = languages.compactMap { ($0["value"] as? String) ?? ($0["code"] as? String) }
            let titles = languages.compactMap { ($0["code"] as? String).map(languageTitle) }
            let single = sourceJSON["languageSelectType"] as? String == "single"
            let kind: SettingItem.Kind = single
                ? .select(values: values, titles: titles.count == values.count ? titles : nil, defaultValue: values.first)
                : .multiSelect(values: values, titles: titles.count == values.count ? titles : nil, defaultValues: [])
            items.append(SettingItem(id: "languages", key: "languages", title: "Languages", kind: kind))
        }
        return items + SettingItem.parse(settingsJSON)
    }

    /// Items for a 2025 source: language and base URL selection plus `settings.json`.
    static func nextItems(sourceJSON: [String: Any], settingsJSON: Any?) -> [SettingItem] {
        let info = sourceJSON["info"] as? [String: Any] ?? [:]
        let config = sourceJSON["config"] as? [String: Any] ?? [:]
        var general: [SettingItem] = []
        if let languages = info["languages"] as? [String], languages.count > 1 {
            let titles = languages.map(languageTitle)
            if config["languageSelectType"] as? String == "single" {
                general.append(SettingItem(id: "language", key: "language", title: "Language",
                                           kind: .select(values: languages, titles: titles, defaultValue: languages.first)))
            } else {
                general.append(SettingItem(id: "languages", key: "languages", title: "Languages",
                                           kind: .multiSelect(values: languages, titles: titles, defaultValues: [])))
            }
        }
        if config["allowsBaseUrlSelect"] as? Bool == true, let urls = info["urls"] as? [String], urls.count > 1 {
            general.append(SettingItem(id: "url", key: "url", title: "Website",
                                       kind: .select(values: urls, titles: nil, defaultValue: urls.first)))
        }
        var items: [SettingItem] = []
        if !general.isEmpty {
            items.append(SettingItem(id: "general", key: nil, title: "", kind: .group(footer: nil, items: general)))
        }
        return items + SettingItem.parse(settingsJSON)
    }
}

/// Settings of a legacy source: plist values in `UserDefaults` at `aidoku.<id>.<key>`.
final class AidokuLegacyStore: SettingsStore, @unchecked Sendable {
    let sourceId: String
    init(sourceId: String) { self.sourceId = sourceId }

    private func name(_ key: String) -> String { AidokuSettings.legacyKey(sourceId, key) }
    private var defaults: UserDefaults { .standard }

    func bool(_ key: String) -> Bool? { defaults.object(forKey: name(key)) as? Bool }
    func string(_ key: String) -> String? { defaults.string(forKey: name(key)) }
    func strings(_ key: String) -> [String]? { defaults.stringArray(forKey: name(key)) }
    func number(_ key: String) -> Double? { (defaults.object(forKey: name(key)) as? NSNumber)?.doubleValue }

    func set(_ key: String, _ value: SettingValue) {
        switch value {
        case .bool(let v): defaults.set(v, forKey: name(key))
        case .string(let v): defaults.set(v, forKey: name(key))
        case .strings(let v): defaults.set(v, forKey: name(key))
        case .int(let v): defaults.set(v, forKey: name(key))
        case .double(let v): defaults.set(v, forKey: name(key))
        }
    }

    func notify(_ name: String) {}

    func reset() {
        let prefix = AidokuSettings.legacyKey(sourceId, "")
        for key in defaults.dictionaryRepresentation().keys where key.hasPrefix(prefix) {
            defaults.removeObject(forKey: key)
        }
    }
}

/// Settings of a 2025 source: postcard-encoded values in `UserDefaults` at `aidoku2.<id>.<key>`.
final class AidokuNextStore: SettingsStore, @unchecked Sendable {
    let sourceId: String
    private let onNotify: @Sendable (String) -> Void
    init(sourceId: String, notify: @escaping @Sendable (String) -> Void) {
        self.sourceId = sourceId
        onNotify = notify
    }

    private func name(_ key: String) -> String { AidokuSettings.nextKey(sourceId, key) }
    private func data(_ key: String) -> Data? { UserDefaults.standard.data(forKey: name(key)) }

    func bool(_ key: String) -> Bool? {
        guard let data = data(key) else { return nil }
        var r = PostcardReader(data)
        return try? r.bool()
    }

    func string(_ key: String) -> String? {
        guard let data = data(key) else { return nil }
        var r = PostcardReader(data)
        return try? r.string()
    }

    func strings(_ key: String) -> [String]? {
        guard let data = data(key) else { return nil }
        var r = PostcardReader(data)
        return try? r.stringArray()
    }

    /// Floats are always four bytes; integers are varints (shorter for any realistic setting).
    func number(_ key: String) -> Double? {
        guard let data = data(key) else { return nil }
        var r = PostcardReader(data)
        if data.count == 4, let f = try? r.f32() { return Double(f) }
        return (try? r.i32()).map(Double.init)
    }

    func set(_ key: String, _ value: SettingValue) {
        var w = PostcardWriter()
        switch value {
        case .bool(let v): w.bool(v)
        case .string(let v): w.string(v)
        case .strings(let v): w.stringArray(v)
        case .int(let v): w.i32(Int32(truncatingIfNeeded: v))
        case .double(let v): w.f32(Float(v))
        }
        UserDefaults.standard.set(w.data, forKey: name(key))
    }

    func notify(_ name: String) { onNotify(name) }

    func reset() {
        let prefix = AidokuSettings.nextKey(sourceId, "")
        for key in UserDefaults.standard.dictionaryRepresentation().keys where key.hasPrefix(prefix) {
            UserDefaults.standard.removeObject(forKey: key)
        }
    }
}
