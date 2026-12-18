import Foundation

/// The app's own manga and chapter types, for code where `Manga`/`Chapter` mean the Aidoku wire types.
typealias AppManga = Manga
typealias AppChapter = Chapter

// MARK: - Listings

/// A named list a source can show without a search (for example "Latest" or "Popular").
struct SourceListing: Identifiable, Hashable, Sendable {
    var id: String
    var name: String
    var isList = false
}

// MARK: - Filters

/// One control in a source's filter sheet.
struct SourceFilter: Identifiable, Hashable, Sendable {
    var id: String
    var title: String?
    var hideFromHeader = false
    var kind: Kind

    indirect enum Kind: Hashable, Sendable {
        case text(placeholder: String?)
        case sort(canAscend: Bool, options: [String], defaultIndex: Int?, defaultAscending: Bool)
        case check(name: String?, canExclude: Bool, defaultValue: Bool?)
        case select(isGenre: Bool, tagStyle: Bool, options: [String], ids: [String]?, defaultValue: String?)
        case multiSelect(isGenre: Bool, canExclude: Bool, tagStyle: Bool, options: [String], ids: [String]?,
                         defaultIncluded: [String], defaultExcluded: [String])
        case note(String)
        case range(min: Float?, max: Float?, decimal: Bool)
        case group([SourceFilter])
    }

    /// Value used when the user hasn't touched the filter, if it has one.
    var defaultValue: FilterValue? {
        switch kind {
        case .sort(_, _, let index, let ascending):
            return index.map { .sort(index: $0, ascending: ascending) }
        case .check(_, _, let value):
            return value.map { .check($0 ? 1 : 0) }
        case .select(_, _, _, _, let value):
            return value.map { .select($0) }
        case .multiSelect(_, _, _, _, _, let included, let excluded):
            return included.isEmpty && excluded.isEmpty ? nil : .multi(included: included, excluded: excluded)
        default:
            return nil
        }
    }

    /// Filters and the groups inside them, flattened.
    var flattened: [SourceFilter] {
        if case .group(let children) = kind { return children.flatMap(\.flattened) }
        return [self]
    }
}

/// What the user picked for one filter.
enum FilterValue: Hashable, Sendable {
    case text(String)
    case sort(index: Int, ascending: Bool)
    /// 1 = included, 0 = excluded (only for tri-state filters).
    case check(Int)
    case select(String)
    case multi(included: [String], excluded: [String])
    case range(from: Float?, to: Float?)

    var isEmpty: Bool {
        switch self {
        case .text(let s): s.isEmpty
        case .multi(let i, let e): i.isEmpty && e.isEmpty
        case .select(let s): s.isEmpty
        case .range(let from, let to): from == nil && to == nil
        default: false
        }
    }
}

/// The user's filter choices, keyed by filter id. Missing ids mean "not touched".
struct FilterSelection: Hashable, Sendable {
    var values: [String: FilterValue] = [:]

    var isEmpty: Bool { values.isEmpty }

    mutating func set(_ id: String, _ value: FilterValue?) {
        if let value, !value.isEmpty { values[id] = value } else { values[id] = nil }
    }

    /// The values to send to a source: defaults for untouched filters, the user's choices on top.
    func effective(for filters: [SourceFilter]) -> [(filter: SourceFilter, value: FilterValue)] {
        filters.flatMap(\.flattened).compactMap { filter in
            if let value = values[filter.id] { return (filter, value) }
            if let value = filter.defaultValue { return (filter, value) }
            return nil
        }
    }
}

// MARK: - Home

struct SourceHome: Hashable, Sendable {
    var components: [HomeComponent]
}

struct HomeComponent: Identifiable, Hashable, Sendable {
    var id: Int
    var title: String?
    var subtitle: String?
    var kind: Kind

    enum Kind: Hashable, Sendable {
        case imageScroller([HomeLink], autoScroll: Double?, width: Int?, height: Int?)
        case bigScroller([Manga], autoScroll: Double?)
        case scroller([HomeLink], listing: SourceListing?)
        case mangaList(ranking: Bool, pageSize: Int?, [HomeLink], listing: SourceListing?)
        case mangaChapterList(pageSize: Int?, [HomeChapterEntry], listing: SourceListing?)
        case filters([HomeFilterItem])
        case links([HomeLink])
    }

    var isPlaceholder: Bool {
        switch kind {
        case .imageScroller(let l, _, _, _): l.isEmpty
        case .bigScroller(let m, _): m.isEmpty
        case .scroller(let l, _): l.isEmpty
        case .mangaList(_, _, let l, _): l.isEmpty
        case .mangaChapterList(_, let e, _): e.isEmpty
        case .filters(let f): f.isEmpty
        case .links(let l): l.isEmpty
        }
    }
}

struct HomeLink: Hashable, Sendable {
    enum Action: Hashable, Sendable {
        case url(URL)
        case listing(SourceListing)
        case manga(Manga)
    }

    var title: String
    var subtitle: String?
    var imageURL: URL?
    var action: Action?
}

struct HomeChapterEntry: Hashable, Sendable {
    var manga: Manga
    var chapter: Chapter
}

struct HomeFilterItem: Hashable, Sendable {
    var title: String
    var selection: FilterSelection?
}

// MARK: - Source settings

/// One row of a source's settings screen (Aidoku `settings.json`).
struct SettingItem: Identifiable, Hashable, Sendable {
    var id: String
    var key: String?
    var title: String
    var subtitle: String?
    /// Only shown while this toggle setting is on / off.
    var requires: String?
    var requiresFalse: String?
    var notification: String?
    var kind: Kind

    indirect enum Kind: Hashable, Sendable {
        case group(footer: String?, items: [SettingItem])
        case page(items: [SettingItem])
        case toggle(defaultValue: Bool)
        case select(values: [String], titles: [String]?, defaultValue: String?)
        case multiSelect(values: [String], titles: [String]?, defaultValues: [String])
        case stepper(min: Double, max: Double, step: Double, defaultValue: Double?)
        case segment(options: [String], defaultIndex: Int)
        case text(placeholder: String?, secure: Bool, defaultValue: String?)
        case link(URL)
        case button(confirmTitle: String?, destructive: Bool)
        case editableList(placeholder: String?, defaultValues: [String])
    }
}

enum SettingValue: Sendable, Hashable {
    case bool(Bool)
    case string(String)
    case strings([String])
    case int(Int)
    case double(Double)
}

/// Where a source keeps its settings.
protocol SettingsStore: AnyObject, Sendable {
    func bool(_ key: String) -> Bool?
    func string(_ key: String) -> String?
    func strings(_ key: String) -> [String]?
    func number(_ key: String) -> Double?
    func set(_ key: String, _ value: SettingValue)
    /// Tells the source a button was pressed or a setting with a `notification` changed.
    func notify(_ name: String)
    /// Forgets every stored value so defaults apply again.
    func reset()
}

struct SourceSettings: Sendable {
    var items: [SettingItem]
    var store: any SettingsStore
}

extension SettingItem {
    /// Parses the items of an Aidoku `settings.json` (a bare array, or an object with `items`).
    static func parse(_ json: Any?, path: String = "") -> [SettingItem] {
        var list: [Any] = []
        if let array = json as? [Any] { list = array }
        else if let object = json as? [String: Any], let items = object["items"] as? [Any] { list = items }

        return list.enumerated().compactMap { index, raw in
            guard let d = raw as? [String: Any], let type = d["type"] as? String else { return nil }
            let key = d["key"] as? String
            let id = key ?? "\(path)/\(index)"
            let title = d["title"] as? String ?? ""
            func strings(_ name: String) -> [String]? { (d[name] as? [Any])?.map { "\($0)" } }
            func number(_ name: String) -> Double? { (d[name] as? NSNumber)?.doubleValue }
            let kind: Kind
            switch type {
            case "group":
                kind = .group(footer: d["footer"] as? String, items: parse(d["items"], path: id))
            case "page":
                kind = .page(items: parse(d["items"], path: id))
            case "switch", "toggle":
                kind = .toggle(defaultValue: d["default"] as? Bool ?? false)
            case "select", "picker":
                kind = .select(values: strings("values") ?? [], titles: strings("titles"), defaultValue: d["default"] as? String)
            case "multi-select", "multi-single-select":
                kind = .multiSelect(values: strings("values") ?? [], titles: strings("titles"), defaultValues: strings("default") ?? [])
            case "stepper":
                kind = .stepper(min: number("minimumValue") ?? 0, max: number("maximumValue") ?? 100,
                                step: number("stepValue") ?? 1, defaultValue: number("default"))
            case "segment":
                kind = .segment(options: strings("options") ?? [], defaultIndex: (d["default"] as? Int) ?? 0)
            case "text":
                kind = .text(placeholder: d["placeholder"] as? String, secure: d["secure"] as? Bool ?? false,
                             defaultValue: d["default"] as? String)
            case "link":
                guard let url = (d["url"] as? String).flatMap(URL.init(string:)) else { return nil }
                kind = .link(url)
            case "button":
                kind = .button(confirmTitle: d["confirmTitle"] as? String, destructive: d["destructive"] as? Bool ?? false)
            case "editable-list":
                kind = .editableList(placeholder: d["placeholder"] as? String, defaultValues: strings("default") ?? [])
            default:
                return nil // login and other unsupported kinds
            }
            return SettingItem(id: id, key: key, title: title, subtitle: d["subtitle"] as? String,
                               requires: d["requires"] as? String, requiresFalse: d["requiresFalse"] as? String,
                               notification: d["notification"] as? String, kind: kind)
        }
    }
}

// MARK: - Filters from JSON

extension SourceFilter {
    /// Parses an Aidoku `filters.json` (2025 format).
    static func parse(_ json: Any?) -> [SourceFilter] {
        guard let list = json as? [Any] else { return [] }
        return list.enumerated().compactMap { index, raw in
            guard let d = raw as? [String: Any], let type = d["type"] as? String else { return nil }
            func strings(_ name: String) -> [String]? { (d[name] as? [Any])?.map { "\($0)" } }
            let title = d["title"] as? String
            let id = d["id"] as? String ?? title ?? "\(type)-\(index)"
            let kind: Kind
            switch type {
            case "text", "title", "author":
                kind = .text(placeholder: d["placeholder"] as? String)
            case "sort":
                let def = d["default"] as? [String: Any]
                kind = .sort(canAscend: d["canAscend"] as? Bool ?? true, options: strings("options") ?? [],
                             defaultIndex: def?["index"] as? Int, defaultAscending: def?["ascending"] as? Bool ?? false)
            case "check":
                kind = .check(name: d["name"] as? String, canExclude: d["canExclude"] as? Bool ?? false,
                              defaultValue: d["default"] as? Bool)
            case "select":
                let genre = d["isGenre"] as? Bool ?? false
                kind = .select(isGenre: genre, tagStyle: d["usesTagStyle"] as? Bool ?? genre, options: strings("options") ?? [],
                               ids: strings("ids"), defaultValue: d["default"] as? String)
            case "multi-select":
                let genre = d["isGenre"] as? Bool ?? false
                kind = .multiSelect(isGenre: genre, canExclude: d["canExclude"] as? Bool ?? false,
                                    tagStyle: d["usesTagStyle"] as? Bool ?? genre, options: strings("options") ?? [],
                                    ids: strings("ids"), defaultIncluded: strings("defaultIncluded") ?? [],
                                    defaultExcluded: strings("defaultExcluded") ?? [])
            case "note":
                kind = .note(d["text"] as? String ?? "")
            case "range":
                kind = .range(min: (d["min"] as? NSNumber)?.floatValue, max: (d["max"] as? NSNumber)?.floatValue,
                              decimal: d["decimal"] as? Bool ?? false)
            default:
                return nil
            }
            return SourceFilter(id: id, title: title, hideFromHeader: d["hideFromHeader"] as? Bool ?? false, kind: kind)
        }
    }

    /// Parses the legacy (aidoku-rs 0.2) `filters.json`, where groups nest and ids are optional.
    /// Ids look like `index:type:name` (prefixed by their group), and `raw` receives each filter's JSON by id.
    static func parseLegacy(_ json: Any?, prefix: String = "", raw: inout [String: [String: Any]]) -> [SourceFilter] {
        guard let list = json as? [Any] else { return [] }
        var result: [SourceFilter] = []
        for (index, item) in list.enumerated() {
            guard let d = item as? [String: Any], let type = d["type"] as? String else { continue }
            let name = d["name"] as? String ?? ""
            func strings(_ key: String) -> [String]? { (d[key] as? [Any])?.map { "\($0)" } }
            let id = "\(prefix)\(index):\(type):\(name)"
            raw[id] = d
            switch type {
            case "title", "author", "text":
                result.append(SourceFilter(id: id, title: name, kind: .text(placeholder: nil)))
            case "check", "genre":
                result.append(SourceFilter(id: id, title: nil,
                                           kind: .check(name: name, canExclude: d["canExclude"] as? Bool ?? false,
                                                        defaultValue: d["default"] as? Bool)))
            case "select":
                let options = strings("options") ?? []
                let selected = (d["default"] as? Int) ?? 0
                result.append(SourceFilter(id: id, title: name,
                                           kind: .select(isGenre: false, tagStyle: false, options: options,
                                                         ids: options.indices.map(String.init),
                                                         defaultValue: options.indices.contains(selected) ? String(selected) : nil)))
            case "sort":
                let def = d["default"] as? [String: Any]
                result.append(SourceFilter(id: id, title: name,
                                           kind: .sort(canAscend: d["canAscend"] as? Bool ?? true, options: strings("options") ?? [],
                                                       defaultIndex: def?["index"] as? Int ?? 0, defaultAscending: def?["ascending"] as? Bool ?? false)))
            case "group":
                let children = parseLegacy(d["filters"], prefix: id + "/", raw: &raw)
                result.append(SourceFilter(id: id, title: name, kind: .group(children)))
            default:
                continue
            }
        }
        return result
    }
}
