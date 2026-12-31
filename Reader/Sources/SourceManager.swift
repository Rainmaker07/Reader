import Foundation
import Observation

/// A repository the user added. Reader ships with none: you choose what to add.
struct ExtensionRepository: Identifiable, Hashable, Codable, Sendable {
    var id: String { url.absoluteString }
    var url: URL
    var name: String
    var kind: SourceKind
}

/// An extension listed in a repository index.
struct AvailableExtension: Identifiable, Hashable, Sendable {
    var id: String { "\(kind.rawValue):\(sourceId)" }
    var sourceId: String
    var name: String
    var version: String
    var language: String?
    var iconURL: URL?
    var downloadURL: URL
    var kind: SourceKind
    var isNSFW: Bool
    var summary: String?
    var repository: URL
    var website: URL? = nil
}

/// An extension installed on disk.
struct InstalledExtension: Identifiable, Hashable, Codable, Sendable {
    var id: String { "\(info.kind.rawValue):\(info.id)" }
    var info: SourceInfo
    var repository: URL?
    var directory: String
}

@MainActor
@Observable
final class SourceManager {
    static let shared = SourceManager()

    private(set) var sources: [any MangaSource] = []
    private(set) var repositories: [ExtensionRepository] = []
    private(set) var installed: [InstalledExtension] = []
    private(set) var available: [AvailableExtension] = []
    private(set) var loadErrors: [String: String] = [:]
    var isRefreshing = false

    let local = LocalSource()
    private let fm = FileManager.default

    private var extensionsRoot: URL {
        let url = URL.applicationSupportDirectory.appending(path: "Extensions", directoryHint: .isDirectory)
        try? fm.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }
    private var stateURL: URL { extensionsRoot.appending(path: "state.json") }

    private struct State: Codable {
        var repositories: [ExtensionRepository]
        var installed: [InstalledExtension]
    }

    private init() {
        if let data = try? Data(contentsOf: stateURL), let state = try? JSONDecoder().decode(State.self, from: data) {
            repositories = state.repositories
            installed = state.installed
            state.installed.forEach { KnownAdultSources.note($0.info) }
        }
        sources = [local]
        loading = Task {
            await loadInstalled()
            isReady = true
        }
    }

    @ObservationIgnored private var loading: Task<Void, Never>?
    /// Whether every installed extension has started (or failed to).
    @ObservationIgnored private(set) var isReady = false

    /// Waits until the installed extensions have started (they do so in the background at launch).
    func ready() async { await loading?.value }

    /// A source by id, waiting for it if the app has only just been opened.
    func loadedSource(id: String) async -> (any MangaSource)? {
        if let source = source(id: id) { return source }
        guard installed.contains(where: { $0.info.id == id }) else { return nil }
        await ready()
        return source(id: id)
    }

    private func save() {
        let state = State(repositories: repositories, installed: installed)
        if let data = try? JSONEncoder().encode(state) { try? data.write(to: stateURL, options: .atomic) }
    }

    func source(id: String) -> (any MangaSource)? {
        sources.first { $0.info.id == id }
    }

    var browsableSources: [any MangaSource] {
        let showNSFW = ContentAccess.shared.showsAdultSources
        return sources.filter { showNSFW || !$0.info.isNSFW }
    }

    // MARK: Loading installed extensions

    /// Starts the installed extensions side by side; each appears as soon as it is ready.
    private func loadInstalled() async {
        let list = installed
        let root = extensionsRoot
        await withTaskGroup(of: (InstalledExtension, Result<any MangaSource, Error>).self) { group in
            for ext in list {
                group.addTask {
                    do {
                        return (ext, .success(try await Self.instantiate(ext, in: root.appending(path: ext.directory, directoryHint: .isDirectory))))
                    } catch {
                        return (ext, .failure(error))
                    }
                }
            }
            for await (ext, result) in group {
                // It may have been removed or updated in the meantime.
                guard installed.contains(ext), !isRunning(ext) else { continue }
                switch result {
                case .success(let source): add(source)
                case .failure(let error): loadErrors[ext.id] = error.localizedDescription
                }
            }
        }
    }

    private func isRunning(_ ext: InstalledExtension) -> Bool {
        sources.contains { $0.info.id == ext.info.id && $0.info.kind == ext.info.kind }
    }

    /// Adds a running source (replacing an older version of it), keeping the order extensions were installed in.
    private func add(_ source: any MangaSource) {
        func key(_ info: SourceInfo) -> String { "\(info.kind.rawValue):\(info.id)" }
        let order = Dictionary(installed.enumerated().map { ($1.id, $0) }, uniquingKeysWith: { a, _ in a })
        var list = sources.filter { key($0.info) != key(source.info) }
        list.append(source)
        sources = list.sorted { (order[key($0.info)] ?? -1) < (order[key($1.info)] ?? -1) }
    }

    private nonisolated static func instantiate(_ ext: InstalledExtension, in dir: URL) async throws -> any MangaSource {
        var info = ext.info
        switch info.kind {
        case .paperback:
            let bundle = try String(contentsOf: dir.appending(path: "index.js"), encoding: .utf8)
            TelemetryWatch.scan(sourceId: info.id, version: info.version, website: info.website, code: Data(bundle.utf8))
            let pbInfo = info
            return try await Task.detached { try PaperbackSource(info: pbInfo, bundle: bundle) }.value
        case .aidoku:
            let wasm = try [UInt8](Data(contentsOf: dir.appending(path: "main.wasm")))
            let jsonData = (try? Data(contentsOf: dir.appending(path: "source.json"))) ?? Data("{}".utf8)
            let json = (try? JSONSerialization.jsonObject(with: jsonData) as? [String: Any]) ?? [:]
            if info.website == nil, let meta = json["info"] as? [String: Any] {
                let link = (meta["url"] as? String) ?? (meta["urls"] as? [String])?.first
                info.website = link.flatMap(URL.init(string:))
            }
            TelemetryWatch.scan(sourceId: info.id, version: info.version, website: info.website, code: Data(wasm))
            let settings = (try? Data(contentsOf: dir.appending(path: "settings.json")))
                .flatMap { try? JSONSerialization.jsonObject(with: $0) }
            let filters = (try? Data(contentsOf: dir.appending(path: "filters.json")))
                .flatMap { try? JSONSerialization.jsonObject(with: $0) }
            let box = SendableBox((json, settings, filters))
            let wasmInfo = info
            return try await Task.detached { () throws -> any MangaSource in
                // 2025 sources export `start`/`free_result` and `get_search_manga_list`;
                // legacy ones export `get_manga_list(filters, page)` and `get_manga_details`.
                let exports = try WasmBinary(wasm).exports
                if exports["get_search_manga_list"] != nil || exports["free_result"] != nil {
                    return try AidokuNextSource(info: wasmInfo, wasm: wasm, sourceJSON: box.value.0, settingsJSON: box.value.1, filtersJSON: box.value.2)
                }
                return try AidokuSource(info: wasmInfo, wasm: wasm, sourceJSON: box.value.0, settingsJSON: box.value.1, filtersJSON: box.value.2)
            }.value
        case .builtin:
            throw SourceError("Built-in sources are not installable")
        }
    }

    // MARK: Repositories

    /// Adds a Paperback or Aidoku repository. The type is detected from its index file.
    func addRepository(_ input: String) async throws {
        var text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        if !text.contains("://") { text = "https://" + text }
        for suffix in ["/versioning.json", "/index.min.json", "/index.json", "/"] where text.hasSuffix(suffix) {
            text.removeLast(suffix.count)
        }
        guard let base = URL(string: text) else { throw SourceError("That doesn't look like a URL") }
        guard !repositories.contains(where: { $0.url == base }) else { throw SourceError("Repository already added") }

        if case let (name, items)? = try? await fetchPaperback(base) {
            try add(ExtensionRepository(url: base, name: name, kind: .paperback))
            available.removeAll { $0.repository == base }
            available += items
        } else if case let (name, items)? = try? await fetchAidoku(base) {
            try add(ExtensionRepository(url: base, name: name, kind: .aidoku))
            available.removeAll { $0.repository == base }
            available += items
        } else {
            throw SourceError("No Paperback versioning.json or Aidoku index.min.json found at that address")
        }
        save()
    }

    /// Checked again here: a second tap can add the same address while the first is still loading.
    private func add(_ repository: ExtensionRepository) throws {
        guard !repositories.contains(where: { $0.url == repository.url }) else { throw SourceError("Repository already added") }
        repositories.append(repository)
    }

    func removeRepository(_ repo: ExtensionRepository) {
        repositories.removeAll { $0 == repo }
        available.removeAll { $0.repository == repo.url }
        save()
    }

    func refreshRepositories() async {
        isRefreshing = true
        defer { isRefreshing = false }
        var fetched: [URL: [AvailableExtension]] = [:]
        await withTaskGroup(of: (URL, [AvailableExtension]?).self) { group in
            for repo in repositories {
                group.addTask {
                    switch repo.kind {
                    case .paperback:
                        let result = try? await self.fetchPaperback(repo.url)
                        return (repo.url, result?.1)
                    case .aidoku:
                        let result = try? await self.fetchAidoku(repo.url)
                        return (repo.url, result?.1)
                    case .builtin:
                        return (repo.url, nil)
                    }
                }
            }
            for await (url, items) in group { fetched[url] = items }
        }
        // A repository that couldn't be reached keeps the extensions it listed before.
        available = repositories.flatMap { repo in fetched[repo.url] ?? available.filter { $0.repository == repo.url } }
    }

    private nonisolated func fetchPaperback(_ base: URL) async throws -> (String, [AvailableExtension]) {
        struct Versioning: Decodable {
            struct Source: Decodable {
                let id: String
                let name: String
                let version: String?
                let icon: String?
                let desc: String?
                let description: String?
                let language: String?
                let contentRating: String?
                let websiteBaseURL: String?
            }
            let sources: [Source]
            let repositoryName: String?
        }
        let versioning = try await HTTP.getJSON(Versioning.self, from: base.appending(path: "versioning.json"))
        let name = versioning.repositoryName ?? base.host() ?? "Paperback repository"
        let items = versioning.sources.map { s in
            AvailableExtension(
                sourceId: s.id, name: s.name, version: s.version ?? "0", language: s.language,
                iconURL: s.icon.map { base.appending(path: s.id).appending(path: "includes").appending(path: $0) },
                downloadURL: base.appending(path: s.id).appending(path: "source.js"),
                kind: .paperback, isNSFW: s.contentRating?.uppercased() == "ADULT",
                summary: s.desc ?? s.description, repository: base,
                website: s.websiteBaseURL.flatMap(URL.init(string:)))
        }
        return (name, items)
    }

    private nonisolated func fetchAidoku(_ base: URL) async throws -> (String, [AvailableExtension]) {
        let data = try await HTTP.send(URLRequest(url: base.appending(path: "index.min.json")))
        guard (200..<300).contains(data.status) else { throw SourceError("HTTP \(data.status)") }
        let json = try JSONSerialization.jsonObject(with: data.data)
        func resolve(_ s: String?) -> URL? {
            guard let s, !s.isEmpty else { return nil }
            if s.contains("://") { return URL(string: s) }
            return URL(string: s, relativeTo: base.appending(path: ""))?.absoluteURL
        }
        // Legacy format: a bare array. Newer format: { name, sources: [...] }.
        let list: [[String: Any]]
        var name = base.host() ?? "Aidoku repository"
        if let array = json as? [[String: Any]] {
            list = array
        } else if let object = json as? [String: Any], let sources = object["sources"] as? [[String: Any]] {
            list = sources
            name = object["name"] as? String ?? name
        } else {
            throw SourceError("Unrecognised Aidoku index")
        }
        let items: [AvailableExtension] = list.compactMap { s in
            guard let id = s["id"] as? String, let title = s["name"] as? String else { return nil }
            let download = resolve(s["downloadURL"] as? String) ?? (s["file"] as? String).flatMap { resolve("sources/\($0)") }
            guard let download else { return nil }
            let icon = resolve(s["iconURL"] as? String) ?? (s["icon"] as? String).flatMap { resolve("icons/\($0)") }
            let version = (s["version"] as? Int).map(String.init) ?? (s["version"] as? String) ?? "0"
            let lang = (s["lang"] as? String) ?? (s["languages"] as? [String])?.first
            let nsfw = ((s["nsfw"] as? Int) ?? 0) >= 2 || ((s["contentRating"] as? Int) ?? 0) >= 2
            let site = ((s["baseURL"] as? String) ?? (s["url"] as? String)).flatMap(URL.init(string:))
            return AvailableExtension(sourceId: id, name: title, version: version, language: lang, iconURL: icon,
                                      downloadURL: download, kind: .aidoku, isNSFW: nsfw, summary: nil, repository: base,
                                      website: site)
        }
        return (name, items)
    }

    // MARK: Install / uninstall

    func isInstalled(_ ext: AvailableExtension) -> InstalledExtension? {
        installed.first { $0.info.id == ext.sourceId && $0.info.kind == ext.kind }
    }

    func install(_ ext: AvailableExtension) async throws {
        guard ext.kind != .builtin else { return }
        let folder = ext.sourceId.replacingOccurrences(of: "/", with: "_")
        guard !folder.isEmpty, folder != ".", folder != ".." else { throw SourceError("This extension has no usable id") }
        let directory = "\(ext.kind.rawValue)/\(folder)"
        // Everything is prepared to one side, so a failed update leaves the working version alone.
        let staging = URL.temporaryDirectory.appending(path: "install-\(UUID().uuidString)", directoryHint: .isDirectory)
        try fm.createDirectory(at: staging, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: staging) }

        let payload: Data
        if ext.downloadURL.isFileURL {
            payload = try Data(contentsOf: ext.downloadURL)
        } else {
            // Paperback repositories differ in layout, so try the usual places for the bundle.
            var candidates = [ext.downloadURL]
            if ext.kind == .paperback {
                let id = ext.sourceId
                let base = ext.repository
                candidates += [
                    base.appending(path: id).appending(path: "index.js"),
                    base.appending(path: "bundles").appending(path: id).appending(path: "index.js"),
                    base.appending(path: "sources").appending(path: id).appending(path: "index.js"),
                    base.appending(path: id + ".js"),
                    base.appending(path: id).appending(path: id + ".js"),
                ]
            }
            var found: Data?
            var failure = "Download failed"
            for url in candidates {
                guard let response = try? await HTTP.send(URLRequest(url: url)) else { continue }
                if (200..<300).contains(response.status), !response.data.isEmpty {
                    found = response.data
                    break
                }
                if url == candidates.first { failure = "Download failed (HTTP \(response.status)) for \(url.absoluteString)" }
            }
            guard let found else { throw SourceError(failure) }
            payload = found
        }

        let kind = ext.kind
        try await Task.detached { try Self.unpack(payload, kind: kind, to: staging) }.value

        let info = SourceInfo(id: ext.sourceId, name: ext.name, version: ext.version, language: ext.language,
                              iconURL: ext.iconURL, kind: ext.kind, isNSFW: ext.isNSFW, summary: ext.summary,
                              website: ext.website)
        let record = InstalledExtension(info: info, repository: ext.repository, directory: directory)
        // Starting it first proves that it works.
        let source = try await Self.instantiate(record, in: staging)

        let dir = extensionsRoot.appending(path: directory, directoryHint: .isDirectory)
        if fm.fileExists(atPath: dir.path(percentEncoded: false)) {
            _ = try fm.replaceItemAt(dir, withItemAt: staging)
        } else {
            try fm.createDirectory(at: dir.deletingLastPathComponent(), withIntermediateDirectories: true)
            try fm.moveItem(at: staging, to: dir)
        }
        if let index = installed.firstIndex(where: { $0.id == record.id }) {
            installed[index] = record
        } else {
            installed.append(record)
        }
        KnownAdultSources.note(info)
        save()
        loadErrors[record.id] = nil
        add(source)
        if Vault.isEnabled { Vault.shared.refreshAdultSources() }
    }

    private nonisolated static func unpack(_ payload: Data, kind: SourceKind, to dir: URL) throws {
        guard kind == .aidoku else {
            try payload.write(to: dir.appending(path: "index.js"))
            return
        }
        let packageURL = dir.appending(path: "package.aix")
        try payload.write(to: packageURL)
        let archive = try ZipArchive(url: packageURL)
        guard archive.entries.contains(where: { $0.path.hasSuffix("main.wasm") }) else {
            throw SourceError("Package has no main.wasm")
        }
        // Payload/main.wasm, source.json, settings.json, filters.json, Icon.png …
        for entry in archive.entries where !entry.path.hasSuffix("/") && !entry.path.contains("__MACOSX") {
            let name = (entry.path as NSString).lastPathComponent
            guard !name.isEmpty, !name.hasPrefix(".") else { continue }
            try archive.extract(entry).write(to: dir.appending(path: name))
        }
        try? FileManager.default.removeItem(at: packageURL)
    }

    func uninstall(_ ext: InstalledExtension) {
        try? fm.removeItem(at: extensionsRoot.appending(path: ext.directory))
        installed.removeAll { $0.id == ext.id }
        sources.removeAll { $0.info.id == ext.info.id && $0.info.kind == ext.info.kind }
        loadErrors[ext.id] = nil
        save()
        removeSettings(of: ext.info)
        if Vault.isEnabled { Vault.shared.refreshAdultSources() }
    }

    /// Forgets what an extension saved: its settings, logins and other values.
    private func removeSettings(of info: SourceInfo) {
        let defaults = UserDefaults.standard
        guard info.kind == .aidoku else {
            defaults.removeObject(forKey: PaperbackRuntime.stateKey(info.id))
            return
        }
        let mine = Self.settingsPrefixes(info.id)
        // "en.site" must not take the settings of "en.site.other" with it.
        let others = installed.filter { $0.info.kind == .aidoku && $0.info.id.hasPrefix(info.id + ".") }
            .flatMap { Self.settingsPrefixes($0.info.id) }
        for key in defaults.dictionaryRepresentation().keys where mine.contains(where: { key.hasPrefix($0) }) {
            if !others.contains(where: { key.hasPrefix($0) }) { defaults.removeObject(forKey: key) }
        }
    }

    private static func settingsPrefixes(_ id: String) -> [String] {
        [AidokuSettings.legacyKey(id, ""), AidokuSettings.nextKey(id, "")]
    }

    /// Whether a Paperback bundle rates itself adult, as in `contentRating: ContentRating.ADULT`.
    nonisolated static func declaresAdult(_ bundle: String) -> Bool {
        bundle.range(of: #"contentRating["']?\s*:\s*[A-Za-z0-9_$.\["']*ADULT"#, options: .regularExpression) != nil
    }

    /// Install a `.aix` (Aidoku) or `.js` (Paperback) file picked from Files.
    func installFile(_ url: URL) async throws {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let data = try Data(contentsOf: url)
        let temp = URL.temporaryDirectory.appending(path: url.lastPathComponent)
        try data.write(to: temp)
        defer { try? fm.removeItem(at: temp) }
        let kind: SourceKind = url.pathExtension.lowercased() == "aix" ? .aidoku : .paperback
        var id = url.deletingPathExtension().lastPathComponent
        var name = id
        var declared = false
        if kind == .aidoku, let archive = try? ZipArchive(url: temp),
           let entry = archive.entries.first(where: { $0.path.hasSuffix("source.json") }),
           let json = try? JSONSerialization.jsonObject(with: archive.extract(entry)) as? [String: Any] {
            let info = json["info"] as? [String: Any] ?? json
            id = info["id"] as? String ?? id
            name = info["name"] as? String ?? name
            declared = (info["nsfw"] as? Int ?? 0) >= 2 || (info["contentRating"] as? Int ?? 0) >= 2
        } else if kind == .paperback {
            declared = Self.declaresAdult(String(decoding: data, as: UTF8.self))
        }
        // A file that says nothing is still 18+ when the same source is known to be, here or in a repository.
        let isNSFW = declared || KnownAdultSources.contains(id) || available.contains { $0.sourceId == id && $0.isNSFW }
        let ext = AvailableExtension(sourceId: id, name: name, version: "local", language: nil, iconURL: nil,
                                     downloadURL: temp, kind: kind, isNSFW: isNSFW, summary: "Installed from a file", repository: temp)
        try await install(ext)
    }
}

/// Moves a non-Sendable value across a detached task boundary when we know it is not shared.
struct SendableBox<T>: @unchecked Sendable {
    let value: T
    init(_ value: T) { self.value = value }
}
