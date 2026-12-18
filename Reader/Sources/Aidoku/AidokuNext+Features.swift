import Foundation

/// Filters, filter values and the home layout of the 2025 Aidoku source API (postcard).
///
/// `Filter` serializes as a struct in a fixed field order (see aidoku-rs `structs/filter.rs`);
/// `FilterValue` and the home types are plain serde enums and structs.
extension AidokuNext {
    // MARK: Filters

    static func decodeFilter(_ r: inout PostcardReader) throws -> SourceFilter {
        let id = try r.option { try $0.string() } ?? ""
        let title = try r.option { try $0.string() }
        let hide = try r.option { try $0.bool() } ?? false
        let type = try r.string()
        let kind: SourceFilter.Kind
        switch type {
        case "text":
            kind = .text(placeholder: try r.option { try $0.string() })
        case "sort":
            let canAscend = try r.option { try $0.bool() } ?? true
            let options = try r.stringArray()
            let def = try r.option { r -> (Int, Bool) in (Int(try r.i32()), try r.bool()) }
            kind = .sort(canAscend: canAscend, options: options, defaultIndex: def?.0, defaultAscending: def?.1 ?? false)
        case "check":
            let name = try r.option { try $0.string() }
            let canExclude = try r.option { try $0.bool() } ?? false
            let def = try r.option { try $0.bool() }
            kind = .check(name: name, canExclude: canExclude, defaultValue: def)
        case "select":
            let genre = try r.option { try $0.bool() } ?? false
            let tag = try r.option { try $0.bool() } ?? genre
            let options = try r.stringArray()
            let ids = try r.option { try $0.stringArray() }
            let def = try r.option { try $0.string() }
            kind = .select(isGenre: genre, tagStyle: tag, options: options, ids: ids, defaultValue: def)
        case "multi-select":
            let genre = try r.option { try $0.bool() } ?? false
            let exclude = try r.option { try $0.bool() } ?? false
            let tag = try r.option { try $0.bool() } ?? genre
            let options = try r.stringArray()
            let ids = try r.option { try $0.stringArray() }
            let included = try r.option { try $0.stringArray() } ?? []
            let excluded = try r.option { try $0.stringArray() } ?? []
            kind = .multiSelect(isGenre: genre, canExclude: exclude, tagStyle: tag, options: options, ids: ids,
                                defaultIncluded: included, defaultExcluded: excluded)
        case "note":
            kind = .note(try r.string())
        case "range":
            let min = try r.option { try $0.f32() }
            let max = try r.option { try $0.f32() }
            let decimal = try r.option { try $0.bool() } ?? false
            kind = .range(min: min, max: max, decimal: decimal)
        default:
            throw PostcardReader.DecodeError()
        }
        return SourceFilter(id: id, title: title, hideFromHeader: hide, kind: kind)
    }

    /// `FilterValue`: Text 0, Sort 1, Check 2, Select 3, MultiSelect 4, Range 5.
    static func encodeFilterValue(_ w: inout PostcardWriter, id: String, value: FilterValue) {
        switch value {
        case .text(let text):
            w.u32(0); w.string(id); w.string(text)
        case .sort(let index, let ascending):
            w.u32(1); w.string(id); w.i32(Int32(index)); w.bool(ascending)
        case .check(let state):
            w.u32(2); w.string(id); w.i32(Int32(state))
        case .select(let selected):
            w.u32(3); w.string(id); w.string(selected)
        case .multi(let included, let excluded):
            w.u32(4); w.string(id); w.stringArray(included); w.stringArray(excluded)
        case .range(let from, let to):
            w.u32(5); w.string(id)
            w.option(from) { $0.f32($1) }
            w.option(to) { $0.f32($1) }
        }
    }

    static func decodeFilterValue(_ r: inout PostcardReader) throws -> (id: String, value: FilterValue) {
        switch try r.u32() {
        case 0: return (try r.string(), .text(try r.string()))
        case 1:
            let id = try r.string()
            return (id, .sort(index: Int(try r.i32()), ascending: try r.bool()))
        case 2:
            let id = try r.string()
            return (id, .check(Int(try r.i32())))
        case 3: return (try r.string(), .select(try r.string()))
        case 4:
            let id = try r.string()
            let included = try r.stringArray()
            return (id, .multi(included: included, excluded: try r.stringArray()))
        case 5:
            let id = try r.string()
            let from = try r.option { try $0.f32() }
            return (id, .range(from: from, to: try r.option { try $0.f32() }))
        default: throw PostcardReader.DecodeError()
        }
    }

    /// The postcard bytes of a `Vec<FilterValue>` for `get_search_manga_list`.
    static func encodeFilterValues(_ pairs: [(filter: SourceFilter, value: FilterValue)]) -> Data {
        var w = PostcardWriter()
        w.varint(UInt64(pairs.count))
        for pair in pairs { encodeFilterValue(&w, id: pair.filter.id, value: pair.value) }
        return w.data
    }

    // MARK: Home

    struct HomeMapping {
        var manga: (AidokuNext.Manga) -> AppManga
        var chapter: (AidokuNext.Chapter) -> AppChapter
    }

    /// `HomeLayout { components: Vec<HomeComponent> }`.
    static func decodeHomeLayout(_ r: inout PostcardReader, _ map: HomeMapping) throws -> [HomeComponent] {
        try r.seq { try decodeHomeComponent(&$0, map) }
    }

    static func decodeHomeComponent(_ r: inout PostcardReader, _ map: HomeMapping) throws -> HomeComponent {
        let title = try r.option { try $0.string() }
        let subtitle = try r.option { try $0.string() }
        let kind: HomeComponent.Kind
        switch try r.u32() {
        case 0:
            let links = try r.seq { try decodeLink(&$0, map) }
            let interval = try r.option { try $0.f32() }
            let width = try r.option { try $0.i32() }
            let height = try r.option { try $0.i32() }
            kind = .imageScroller(links, autoScroll: interval.map(Double.init), width: width.map(Int.init), height: height.map(Int.init))
        case 1:
            let entries = try r.seq { try Manga.decode(&$0) }.map(map.manga)
            let interval = try r.option { try $0.f32() }
            kind = .bigScroller(entries, autoScroll: interval.map(Double.init))
        case 2:
            let links = try r.seq { try decodeLink(&$0, map) }
            kind = .scroller(links, listing: try r.option { try decodeListing(&$0) })
        case 3:
            let ranking = try r.bool()
            let pageSize = try r.option { try $0.i32() }
            let links = try r.seq { try decodeLink(&$0, map) }
            kind = .mangaList(ranking: ranking, pageSize: pageSize.map(Int.init), links, listing: try r.option { try decodeListing(&$0) })
        case 4:
            let pageSize = try r.option { try $0.i32() }
            let entries = try r.seq { r -> HomeChapterEntry in
                let manga = try Manga.decode(&r)
                let chapter = try Chapter.decode(&r)
                return HomeChapterEntry(manga: map.manga(manga), chapter: map.chapter(chapter))
            }
            kind = .mangaChapterList(pageSize: pageSize.map(Int.init), entries, listing: try r.option { try decodeListing(&$0) })
        case 5:
            let items = try r.seq { r -> HomeFilterItem in
                let title = try r.string()
                let values = try r.option { try $0.seq { try decodeFilterValue(&$0) } }
                var selection: FilterSelection?
                if let values {
                    var s = FilterSelection()
                    for (id, value) in values { s.set(id, value) }
                    selection = s
                }
                return HomeFilterItem(title: title, selection: selection)
            }
            kind = .filters(items)
        case 6:
            kind = .links(try r.seq { try decodeLink(&$0, map) })
        default:
            throw PostcardReader.DecodeError()
        }
        return HomeComponent(id: 0, title: title, subtitle: subtitle, kind: kind)
    }

    static func decodeListing(_ r: inout PostcardReader) throws -> SourceListing {
        let l = try Listing.decode(&r)
        return SourceListing(id: l.id, name: l.name, isList: l.kind == 1)
    }

    /// `Link { title, subtitle, image_url, value: Option<LinkValue> }`; LinkValue is Url 0, Listing 1, Manga 2.
    static func decodeLink(_ r: inout PostcardReader, _ map: HomeMapping) throws -> HomeLink {
        let title = try r.string()
        let subtitle = try r.option { try $0.string() }
        let image = try r.option { try $0.string() }
        let action: HomeLink.Action? = try r.option { r in
            switch try r.u32() {
            case 0:
                let s = try r.string()
                return .url(URL(string: s) ?? URL(string: "about:blank")!)
            case 1: return .listing(try decodeListing(&r))
            case 2: return .manga(map.manga(try Manga.decode(&r)))
            default: throw PostcardReader.DecodeError()
            }
        }
        return HomeLink(title: title, subtitle: subtitle?.nilIfEmpty, imageURL: image.flatMap { URL(string: $0) }, action: action)
    }

    /// `HomePartialResult`: Layout 0 (HomeLayout), Component 1 (HomeComponent).
    enum HomePartial {
        case layout([HomeComponent])
        case component(HomeComponent)
    }

    static func decodeHomePartial(_ data: Data, _ map: HomeMapping) -> HomePartial? {
        var r = PostcardReader(data)
        guard let tag = try? r.u32() else { return nil }
        switch tag {
        case 0: return (try? decodeHomeLayout(&r, map)).map { .layout($0) }
        case 1: return (try? decodeHomeComponent(&r, map)).map { .component($0) }
        default: return nil
        }
    }
}
