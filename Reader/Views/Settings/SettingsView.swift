import SwiftUI

struct SettingsView: View {
    @AppStorage("reader.mode") private var readerMode: ReadingMode = .rightToLeft
    @AppStorage("reader.keepAwake") private var keepAwake = true
    @AppStorage("content.showMature") private var showMature = false
    @AppStorage("content.showAdult") private var showAdult = false
    @AppStorage("mangadex.language") private var mangadexLanguage = "en"
    @AppStorage("library.autoAddLocal") private var autoAddLocal = true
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
                Button("Clear Image Cache") {
                    Task {
                        await ImageLoader.shared.clearMemory()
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
                LabeledContent("Version", value: Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.1")
                LabeledContent("Extension Runtimes", value: "JavaScriptCore · WebAssembly")
            } header: {
                Text("About")
            } footer: {
                Text("Reader ships without third-party sources. Repositories you add are your responsibility.")
            }
        }
        .navigationTitle("Settings")
    }
}
