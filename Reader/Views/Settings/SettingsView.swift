import SwiftData
import SwiftUI
import UniformTypeIdentifiers

/// The list of settings pages.
struct SettingsView: View {
    /// With the restricted passcode, anything that could reveal or bypass the hidden content is left out.
    private let access = ContentAccess.shared

    var body: some View {
        Form {
            Section {
                page("Reader", "book", ReaderSettings())
                page("Library", "books.vertical", LibrarySettings())
                page("Downloads & Updates", "arrow.down.circle", DownloadSettings())
                page("Statistics", "chart.bar", StatisticsView())
            }
            Section {
                page("Privacy & Security", "lock", PrivacySettings())
                if !access.restricted { page("Backup", "square.and.arrow.up", BackupSettings()) }
                page("Storage & Network", "internaldrive", StorageSettings())
            }
            Section {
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
    }

    private func page<Page: View>(_ title: String, _ symbol: String, _ destination: Page) -> some View {
        NavigationLink { destination } label: { Label(title, systemImage: symbol) }
    }
}

private struct ReaderSettings: View {
    @AppStorage("reader.mode") private var readerMode: ReadingMode = .rightToLeft
    @AppStorage("reader.useSourceMode") private var useSourceMode = true
    @AppStorage("reader.pullToNext") private var pullToNext = true
    @AppStorage("reader.followFavorites") private var followFavorites = true
    @AppStorage("reader.keepAwake") private var keepAwake = true
    @AppStorage("reader.stripTaps") private var stripTaps = true
    @AppStorage("reader.cropBorders") private var cropBorders = false

    var body: some View {
        Form {
            Section {
                Picker("Default Mode", selection: $readerMode) {
                    ForEach(ReadingMode.allCases) { Label($0.label, systemImage: $0.symbol).tag($0) }
                }
                Toggle("Let Sources Choose the Mode", isOn: $useSourceMode)
            } footer: {
                Text("Some sources set a direction for a title, which then replaces your default mode. Turn this off to use your default instead. Webtoons always scroll from top to bottom. A mode you pick while reading is remembered for that title.")
            }
            Section {
                Toggle("Crop Borders", isOn: $cropBorders)
                Toggle("Tap Top or Bottom to Scroll", isOn: $stripTaps)
                Toggle("Keep Screen Awake", isOn: $keepAwake)
            } footer: {
                Text("Cropping removes the empty margin around pages (not in webtoons). Tapping to scroll applies to webtoons.")
            }
            Section {
                Toggle("Scroll On to Next Chapter", isOn: $pullToNext)
                Toggle("Continue with Next Favorite", isOn: $followFavorites)
            } footer: {
                Text("Pull past the end of a chapter to go on to the next one. With this off, a page with a Next button ends each chapter. Chapters opened from Favorites go on to the next favorite instead of the title's next chapter.")
            }
        }
        .navigationTitle("Reader")
    }
}

private struct LibrarySettings: View {
    @AppStorage("library.showContinue") private var showContinue = true
    @AppStorage("library.autoAddLocal") private var autoAddLocal = true
    @AppStorage("search.openKeyboard") private var searchKeyboard = false

    var body: some View {
        Form {
            Section {
                Toggle("Show Continue Reading", isOn: $showContinue)
                Toggle("Open Keyboard in Browse", isOn: $searchKeyboard)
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
                Toggle("Add Imported Files Automatically", isOn: $autoAddLocal)
                LabeledContent("Folder", value: "Files › On My iPhone › Hardback")
            } header: {
                Text("Local Files")
            } footer: {
                Text("Put one folder per series in the Hardback folder. CBZ, ZIP, PDF and folders of images are supported.")
            }
        }
        .navigationTitle("Library")
    }
}

private struct DownloadSettings: View {
    @AppStorage("library.autoRefresh") private var autoRefresh = true
    @AppStorage(LibraryUpdater.notifyKey) private var notifyUpdates = false
    @AppStorage(DownloadManager.autoKey) private var autoDownload = false
    @AppStorage(DownloadManager.wifiKey) private var wifiOnly = true
    @AppStorage("downloads.deleteAfterRead") private var deleteAfterRead = false

    var body: some View {
        Form {
            Section {
                Toggle("Check for Updates Automatically", isOn: $autoRefresh)
                Toggle("Notify About New Chapters", isOn: Binding(
                    get: { notifyUpdates },
                    set: { on in
                        notifyUpdates = on
                        if on { Task { if await LibraryUpdater.requestNotificationPermission() == false { notifyUpdates = false } } }
                    }))
            } header: {
                Text("Updates")
            } footer: {
                Text("Update checks run when you open the app and now and then in the background, as iOS allows.")
            }
            Section {
                Toggle("Download New Chapters", isOn: $autoDownload)
                Toggle("Only on Wi-Fi", isOn: $wifiOnly)
                Toggle("Delete After Reading", isOn: $deleteAfterRead)
            } header: {
                Text("Downloads")
            } footer: {
                Text("New chapters of titles in your library are downloaded when they are found. You can turn this on or off for single titles from their \u{22EF} menu. Downloads that were waiting continue when you open the app again.")
            }
            Section {
                NavigationLink { DownloadsView() } label: { Label("Downloads", systemImage: "arrow.down.circle") }
            }
        }
        .navigationTitle("Downloads & Updates")
    }
}

private struct PrivacySettings: View {
    @AppStorage(PrivateReading.key) private var privately = false
    @AppStorage("content.showAdult") private var showAdult = false
    @AppStorage(ContentAccess.hideInLibraryKey) private var hideAdultInLibrary = false
    private let access = ContentAccess.shared

    var body: some View {
        Form {
            Section {
                Toggle("Private Reading", isOn: $privately)
            } footer: {
                Text("While on, nothing you read is added to your history, progress or statistics.")
            }
            if !access.restricted {
                Section {
                    Toggle("Show 18+ Extensions", isOn: $showAdult)
                    Toggle("Hide 18+ Titles", isOn: $hideAdultInLibrary)
                } header: {
                    Text("Content")
                } footer: {
                    Text("Hiding leaves them out of Library, Favorites, History and Downloads. Nothing is deleted.")
                }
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
            }
        }
        .navigationTitle("Privacy & Security")
    }
}

private struct StorageSettings: View {
    @AppStorage("network.rateLimit") private var rateMode: RateLimiter.Mode = .normal
    @State private var cacheCleared = false
    @State private var cookiesCleared = false

    var body: some View {
        Form {
            Section {
                Picker("Request Limit", selection: $rateMode) {
                    ForEach(RateLimiter.Mode.allCases) { Text($0.label).tag($0) }
                }
            } header: {
                Text("Network")
            } footer: {
                Text(rateMode.detail + " Hardback also slows down by itself when a site answers \"too many requests\".")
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
        }
        .navigationTitle("Storage & Network")
    }
}

private struct BackupSettings: View {
    @Environment(\.modelContext) private var context
    @Environment(SourceManager.self) private var manager
    @State private var backupDocument: BackupDocument?
    @State private var exportingBackup = false
    @State private var importingBackup = false
    @State private var backupMessage: String?
    @State private var askingBackupPassword = false
    @State private var backupPassword = ""
    @State private var pendingRestore: Data?
    @State private var restorePassword = ""
    @State private var restoring = false

    var body: some View {
        Form {
            Section {
                Button("Back Up Library…", systemImage: "square.and.arrow.up") {
                    backupPassword = ""
                    askingBackupPassword = true
                }
                Button("Restore from Backup…", systemImage: "square.and.arrow.down") { importingBackup = true }
                    .disabled(restoring)
                if restoring {
                    HStack(spacing: 12) {
                        ProgressView()
                        Text("Restoring…").foregroundStyle(.secondary)
                    }
                }
                if let backupMessage { Text(backupMessage).font(.footnote).foregroundStyle(.secondary) }
            } footer: {
                Text("A backup holds your library, tags, favorite chapters, reading progress, statistics, settings and the repositories and extensions you installed. Downloaded chapters, App Lock and extension logins are not included. Add a password to encrypt the file; you'll need it to restore, and it can't be recovered.")
            }
        }
        .navigationTitle("Backup")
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
        restoring = true
        backupMessage = nil
        Task {
            defer { restoring = false }
            do {
                let r = try await BackupManager.restore(data, context: context, manager: manager, password: password)
                var text = "Restored \(r.entries) titles, \(r.favorites) favorite chapters, \(r.progress) progress records and \(r.categories) tags."
                if r.settings > 0 { text += " Your settings were restored too." }
                if !r.failures.isEmpty { text += "\n\nThese didn't work:\n" + r.failures.joined(separator: "\n") }
                backupMessage = text
            } catch { backupMessage = error.localizedDescription }
        }
    }
}
