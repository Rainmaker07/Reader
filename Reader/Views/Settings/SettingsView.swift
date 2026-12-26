import SwiftData
import SwiftUI
import UniformTypeIdentifiers

struct SettingsView: View {
    @AppStorage("reader.mode") private var readerMode: ReadingMode = .rightToLeft
    @AppStorage("reader.useSourceMode") private var useSourceMode = true
    @AppStorage("reader.pullToNext") private var pullToNext = true
    @AppStorage("reader.followFavorites") private var followFavorites = true
    @AppStorage("reader.keepAwake") private var keepAwake = true
    @AppStorage("content.showAdult") private var showAdult = false
    @AppStorage(ContentAccess.hideInLibraryKey) private var hideAdultInLibrary = false
    @AppStorage("search.openKeyboard") private var searchKeyboard = false
    @AppStorage("library.autoAddLocal") private var autoAddLocal = true
    @AppStorage("library.autoRefresh") private var autoRefresh = true
    @AppStorage(LibraryUpdater.notifyKey) private var notifyUpdates = false
    @AppStorage("network.rateLimit") private var rateMode: RateLimiter.Mode = .normal
    @Environment(\.modelContext) private var context
    @Environment(SourceManager.self) private var manager
    /// With the restricted passcode, anything that could reveal or bypass the hidden content is left out.
    private let access = ContentAccess.shared
    @State private var backupDocument: BackupDocument?
    @State private var exportingBackup = false
    @State private var importingBackup = false
    @State private var backupMessage: String?
    @State private var askingBackupPassword = false
    @State private var backupPassword = ""
    @State private var pendingRestore: Data?
    @State private var restorePassword = ""
    @State private var cacheCleared = false
    @State private var cookiesCleared = false

    var body: some View {
        Form {
            Section {
                Picker("Default Mode", selection: $readerMode) {
                    ForEach(ReadingMode.allCases) { Label($0.label, systemImage: $0.symbol).tag($0) }
                }
                Toggle("Let Sources Choose the Mode", isOn: $useSourceMode)
                Toggle("Scroll On to Next Chapter", isOn: $pullToNext)
                Toggle("Continue with Next Favorite", isOn: $followFavorites)
                Toggle("Keep Screen Awake", isOn: $keepAwake)
                Toggle("Open Keyboard in Browse", isOn: $searchKeyboard)
            } header: {
                Text("Reading")
            } footer: {
                Text("Some sources set a direction for a title, which then replaces your default mode. Turn this off to use your default instead. Webtoons always scroll from top to bottom.\n\nPull past the end of a chapter to go on to the next one. With this off, a page with a Next button ends each chapter. Chapters opened from Favorites go on to the next favorite instead of the title's next chapter.")
            }

            Section {
                Toggle("Add Imported Files Automatically", isOn: $autoAddLocal)
                LabeledContent("Folder", value: "Files › On My iPhone › Hardback")
            } header: {
                Text("Local Library")
            } footer: {
                Text("Put one folder per series in the Hardback folder. CBZ, ZIP, PDF and folders of images are supported.")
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
                Picker("Cover Quality", selection: Binding(get: { CoverSettings.shared.quality }, set: { CoverSettings.shared.quality = $0 })) {
                    ForEach(CoverQuality.allCases) { Text($0.label).tag($0) }
                }
            } header: {
                Text("Covers")
            } footer: {
                Text("High asks sites for a larger cover where Hardback knows how, and uses more data and storage. Data Saver uses less of both. How sharp a cover gets depends on what its site offers. Tap the cover on a title's page to see it in full.")
            }

            Section {
                Picker("Request Limit", selection: $rateMode) {
                    ForEach(RateLimiter.Mode.allCases) { Text($0.label).tag($0) }
                }
            } header: {
                Text("Network")
            } footer: {
                Text(rateMode.detail + " Hardback also slows down by itself when a site answers \"too many requests\".")
            }

            if !access.restricted {
                Section {
                    Button("Back Up Library…", systemImage: "square.and.arrow.up") {
                        backupPassword = ""
                        askingBackupPassword = true
                    }
                    Button("Restore from Backup…", systemImage: "square.and.arrow.down") { importingBackup = true }
                    if let backupMessage { Text(backupMessage).font(.footnote).foregroundStyle(.secondary) }
                } header: {
                    Text("Backup")
                } footer: {
                    Text("A backup holds your library, tags, favorite chapters, reading progress and the repositories and extensions you installed. Downloaded chapters are not included. Add a password to encrypt the file; you'll need it to restore, and it can't be recovered.")
                }

            }

            if !access.restricted {
                Section {
                    Toggle("Show 18+ Extensions", isOn: $showAdult)
                    Toggle("Hide 18+ Titles in Library & Favorites", isOn: $hideAdultInLibrary)
                } header: {
                    Text("Content")
                }
            }

            Section("Storage") {
                Button("Clear Image & Search Cache") {
                    Task {
                        await ImageLoader.shared.clearMemory()
                        await SearchCache.shared.clear()
                        HTTP.session.configuration.urlCache?.removeAllCachedResponses()
                        try? FileManager.default.removeItem(at: LocalSource.coverCache)
                        CoverStore.removeAll()
                        TranslationStore.removeAll()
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
                if !access.restricted {
                    NavigationLink {
                        SecurityView()
                    } label: {
                        Label("App Lock", systemImage: "lock")
                    }
                }
                NavigationLink("Privacy & Legal") { LegalView() }
                LabeledContent("Version", value: Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.1")
                LabeledContent("Extension Runtimes", value: "JavaScriptCore · WebAssembly")
            } header: {
                Text("About")
            } footer: {
                Text("Hardback ships without third-party sources. Repositories you add are your responsibility.")
            }
        }
        .navigationTitle("Settings")
        .mangaNavigation()
        .alert("Back Up Library", isPresented: $askingBackupPassword) {
            SecureField("Password", text: $backupPassword)
            Button("Save Backup") {
                if Vault.shared.enabled, backupPassword.isEmpty {
                    backupMessage = "Library encryption is on, so a backup needs a password."
                    return
                }
                do {
                    backupDocument = BackupDocument(data: try BackupManager.make(context: context, manager: manager, password: backupPassword))
                    exportingBackup = true
                } catch { backupMessage = error.localizedDescription }
                backupPassword = ""
            }
            Button("Cancel", role: .cancel) { backupPassword = "" }
        } message: {
            Text(Vault.shared.enabled
                 ? "Choose a password. The backup is encrypted with it."
                 : "Choose a password to encrypt the backup, or leave it empty for a plain file.")
        }
        .alert("Password Needed", isPresented: Binding(get: { pendingRestore != nil }, set: { if !$0 { pendingRestore = nil } }),
               presenting: pendingRestore) { data in
            SecureField("Password", text: $restorePassword)
            Button("Restore") {
                let password = restorePassword
                restorePassword = ""
                restore(data, password: password)
            }
            Button("Cancel", role: .cancel) { restorePassword = "" }
        } message: { _ in
            Text("This backup is encrypted. Enter the password you chose when you made it.")
        }
        .fileExporter(isPresented: $exportingBackup, document: backupDocument, contentType: .json,
                      defaultFilename: "Hardback Backup") { result in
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
                    if BackupCrypto.isEncrypted(data) { pendingRestore = data } else { restore(data, password: "") }
                } catch { backupMessage = error.localizedDescription }
            }
        }
    }

    private func restore(_ data: Data, password: String) {
        Task {
            do {
                let r = try await BackupManager.restore(data, context: context, manager: manager, password: password)
                var text = "Restored \(r.entries) titles, \(r.favorites) favorite chapters, \(r.progress) progress records and \(r.categories) tags."
                if !r.failures.isEmpty { text += "\n\nThese didn't work:\n" + r.failures.joined(separator: "\n") }
                backupMessage = text
            } catch { backupMessage = error.localizedDescription }
        }
    }
}
