import SwiftData
import SwiftUI
import UniformTypeIdentifiers

struct SettingsView: View {
    @AppStorage("reader.mode") private var readerMode: ReadingMode = .rightToLeft
    @AppStorage("reader.keepAwake") private var keepAwake = true
    @AppStorage("content.showMature") private var showMature = false
    @AppStorage("content.showAdult") private var showAdult = false
    @AppStorage("mangadex.language") private var mangadexLanguage = "en"
    @AppStorage("library.autoAddLocal") private var autoAddLocal = true
    @AppStorage("library.autoRefresh") private var autoRefresh = true
    @AppStorage(LibraryUpdater.notifyKey) private var notifyUpdates = false
    @AppStorage("network.rateLimit") private var rateMode: RateLimiter.Mode = .normal
    @Environment(\.modelContext) private var context
    @Environment(SourceManager.self) private var manager
    @State private var backupDocument: BackupDocument?
    @State private var exportingBackup = false
    @State private var importingBackup = false
    @State private var backupMessage: String?
    @State private var cacheCleared = false
    @State private var cookiesCleared = false

    private let languages = ["en": "English", "ja": "Japanese", "es": "Spanish", "es-la": "Spanish (LatAm)",
                             "fr": "French", "de": "German", "it": "Italian", "pt-br": "Portuguese (BR)",
                             "ru": "Russian", "ko": "Korean", "zh": "Chinese", "id": "Indonesian"]

    var body: some View {
        Form {
            Section("Reader") {
                Picker("Default Mode", selection: $readerMode) {
                    ForEach(ReadingMode.allCases) { Label($0.label, systemImage: $0.symbol).tag($0) }
                }
                Toggle("Keep Screen Awake", isOn: $keepAwake)
            }

            Section {
                Toggle("Add Imported Files Automatically", isOn: $autoAddLocal)
                LabeledContent("Folder", value: "Files › On My iPhone › Reader")
            } header: {
                Text("Local Library")
            } footer: {
                Text("Put one folder per series in the Reader folder. CBZ, ZIP, PDF and folders of images are supported.")
            }

            Section {
                Toggle("Check for Updates Automatically", isOn: $autoRefresh)
                Toggle("Notify About New Chapters", isOn: Binding(
                    get: { notifyUpdates },
                    set: { on in
                        notifyUpdates = on
                        if on { Task { if await LibraryUpdater.requestNotificationPermission() == false { notifyUpdates = false } } }
                    }))
                NavigationLink { DownloadsView() } label: { Label("Downloads", systemImage: "arrow.down.circle") }
            } header: {
                Text("Library & Downloads")
            } footer: {
                Text("Update checks run when you open the app and now and then in the background, as iOS allows.")
            }

            Section {
                Picker("Request Limit", selection: $rateMode) {
                    ForEach(RateLimiter.Mode.allCases) { Text($0.label).tag($0) }
                }
            } header: {
                Text("Network")
            } footer: {
                Text(rateMode.detail + " Reader also slows down by itself when a site answers \"too many requests\".")
            }

            Section {
                Button("Back Up Library…", systemImage: "square.and.arrow.up") {
                    do {
                        backupDocument = BackupDocument(data: try BackupManager.make(context: context, manager: manager))
                        exportingBackup = true
                    } catch { backupMessage = error.localizedDescription }
                }
                Button("Restore from Backup…", systemImage: "square.and.arrow.down") { importingBackup = true }
                if let backupMessage { Text(backupMessage).font(.footnote).foregroundStyle(.secondary) }
            } header: {
                Text("Backup")
            } footer: {
                Text("A backup holds your library, shelves, reading progress and the repositories and extensions you installed. Downloaded chapters are not included.")
            }

            Section("MangaDex") {
                Picker("Language", selection: $mangadexLanguage) {
                    ForEach(languages.sorted { $0.value < $1.value }, id: \.key) { Text($0.value).tag($0.key) }
                }
                Toggle("Show Suggestive Content", isOn: $showMature)
            }

            Section {
                Toggle("Show 18+ Extensions", isOn: $showAdult)
            } header: {
                Text("Content")
            }

            Section("Storage") {
                Button("Clear Image & Search Cache") {
                    Task {
                        await ImageLoader.shared.clearMemory()
                        await SearchCache.shared.clear()
                        HTTP.session.configuration.urlCache?.removeAllCachedResponses()
                        try? FileManager.default.removeItem(at: LocalSource.coverCache)
                        cacheCleared = true
                    }
                }
                if cacheCleared { Text("Cache cleared").foregroundStyle(.secondary) }
                Button("Clear Cookies", role: .destructive) {
                    Task {
                        await Cloudflare.clearAllCookies()
                        cookiesCleared = true
                    }
                }
                if cookiesCleared { Text("Cookies cleared. Sites may ask you to pass Cloudflare checks or log in again.").foregroundStyle(.secondary) }
            }

            Section {
                NavigationLink {
                    SecurityView()
                } label: {
                    Label("App Lock", systemImage: "lock")
                }
                NavigationLink("Privacy & Legal") { LegalView() }
                LabeledContent("Version", value: Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.1")
                LabeledContent("Extension Runtimes", value: "JavaScriptCore · WebAssembly")
            } header: {
                Text("About")
            } footer: {
                Text("Reader ships without third-party sources. Repositories you add are your responsibility.")
            }
        }
        .navigationTitle("Settings")
        .mangaNavigation()
        .fileExporter(isPresented: $exportingBackup, document: backupDocument, contentType: .json,
                      defaultFilename: "Reader Backup") { result in
            if case .failure(let error) = result { backupMessage = error.localizedDescription }
            else { backupMessage = "Backup saved." }
        }
        .fileImporter(isPresented: $importingBackup, allowedContentTypes: [.json]) { result in
            Task {
                do {
                    let url = try result.get()
                    let scoped = url.startAccessingSecurityScopedResource()
                    defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                    let data = try Data(contentsOf: url)
                    let r = try await BackupManager.restore(data, context: context, manager: manager)
                    var text = "Restored \(r.entries) titles, \(r.progress) progress records, \(r.categories) shelves."
                    if !r.failures.isEmpty { text += " \(r.failures.count) items failed." }
                    backupMessage = text
                } catch { backupMessage = error.localizedDescription }
            }
        }
    }
}
