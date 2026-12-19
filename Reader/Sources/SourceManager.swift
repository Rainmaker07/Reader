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
        }
        sources = [local]
        Task { await loadInstalled() }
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

    func loadInstalled() async {
        var loaded: [any MangaSource] = [local]
        var errors: [String: String] = [:]
        for ext in installed {
            do {
                loaded.append(try await instantiate(ext))
            } catch {
                errors[ext.id] = error.localizedDescription
            }
        }
        sources = loaded
        loadErrors = errors
    }

    private func instantiate(_ ext: InstalledExtension) async throws -> any MangaSource {
        let dir = extensionsRoot.appending(path: ext.directory, directoryHint: .isDirectory)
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
            repositories.append(ExtensionRepository(url: base, name: name, kind: .paperback))
            available.removeAll { $0.repository == base }
            available += items
        } else if case let (name, items)? = try? await fetchAidoku(base) {
            repositories.append(ExtensionRepository(url: base, name: name, kind: .aidoku))
            available.removeAll { $0.repository == base }
            available += items
        } else {
            throw SourceError("No Paperback versioning.json or Aidoku index.min.json found at that address")
        }
        save()
    }

    func removeRepository(_ repo: ExtensionRepository) {
        repositories.removeAll { $0 == repo }
        available.removeAll { $0.repository == repo.url }
        save()
    }

    func refreshRepositories() async {
        isRefreshing = true
        defer { isRefreshing = false }
        var all: [AvailableExtension] = []
        for repo in repositories {
            switch repo.kind {
            case .paperback: if case let (_, items)? = try? await fetchPaperback(repo.url) { all += items }
            case .aidoku: if case let (_, items)? = try? await fetchAidoku(repo.url) { all += items }
            case .builtin: break
            }
        }
        available = all
    }

    private func fetchPaperback(_ base: URL) async throws -> (String, [AvailableExtension]) {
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

    private func fetchAidoku(_ base: URL) async throws -> (String, [AvailableExtension]) {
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
        let directory = "\(ext.kind.rawValue)/\(ext.sourceId.replacingOccurrences(of: "/", with: "_"))"
        let dir = extensionsRoot.appending(path: directory, directoryHint: .isDirectory)
        try? fm.removeItem(at: dir)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)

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

        switch ext.kind {
        case .paperback:
            try payload.write(to: dir.appending(path: "index.js"))
        case .aidoku:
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
            try? fm.removeItem(at: packageURL)
        case .builtin:
            return
        }

        let info = SourceInfo(id: ext.sourceId, name: ext.name, version: ext.version, language: ext.language,
                              iconURL: ext.iconURL, kind: ext.kind, isNSFW: ext.isNSFW, summary: ext.summary,
                              website: ext.website)
        let record = InstalledExtension(info: info, repository: ext.repository, directory: directory)
        installed.removeAll { $0.id == record.id }
        installed.append(record)
        save()

        do {
            let source = try await instantiate(record)
            sources.removeAll { $0.info.id == info.id && $0.info.kind == info.kind }
            sources.append(source)
            loadErrors[record.id] = nil
        } catch {
            loadErrors[record.id] = error.localizedDescription
            throw error
        }
    }

    func uninstall(_ ext: InstalledExtension) {
        try? fm.removeItem(at: extensionsRoot.appending(path: ext.directory))
        installed.removeAll { $0.id == ext.id }
        sources.removeAll { $0.info.id == ext.info.id && $0.info.kind == ext.info.kind }
        loadErrors[ext.id] = nil
        save()
    }

    /// Install a `.aix` (Aidoku) or `.js` (Paperback) file picked from Files.
    func installFile(_ url: URL) async throws {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let data = try Data(contentsOf: url)
        let temp = URL.temporaryDirectory.appending(path: url.lastPathComponent)
        try data.write(to: temp)
        let kind: SourceKind = url.pathExtension.lowercased() == "aix" ? .aidoku : .paperback
        var id = url.deletingPathExtension().lastPathComponent
        var name = id
        if kind == .aidoku, let archive = try? ZipArchive(url: temp),
           let entry = archive.entries.first(where: { $0.path.hasSuffix("source.json") }),
           let json = try? JSONSerialization.jsonObject(with: archive.extract(entry)) as? [String: Any] {
            let info = json["info"] as? [String: Any] ?? json
            id = info["id"] as? String ?? id
            name = info["name"] as? String ?? name
        }
        let ext = AvailableExtension(sourceId: id, name: name, version: "local", language: nil, iconURL: nil,
                                     downloadURL: temp, kind: kind, isNSFW: false, summary: "Installed from a file", repository: temp)
        try await install(ext)
    }
}

/// Moves a non-Sendable value across a detached task boundary when we know it is not shared.
struct SendableBox<T>: @unchecked Sendable {
    let value: T
    init(_ value: T) { self.value = value }
}
