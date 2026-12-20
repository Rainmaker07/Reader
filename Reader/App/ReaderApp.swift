import SwiftData
import SwiftUI

@main
struct ReaderApp: App {
    @Environment(\.scenePhase) private var scenePhase
    @State private var host = ContainerHost.shared

    init() {
        HTTP.detectUserAgent()
        BackgroundRefresh.register()
    }

    var body: some Scene {
        WindowGroup {
            RootView()
                .environment(SourceManager.shared)
                .id(host.generation)
                .modelContainer(host.container)
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .background { BackgroundRefresh.schedule() }
            if phase != .active { Vault.shared.flushNow() }
            AppLock.shared.phaseChanged(phase)
        }
    }
}

/// Everything needed to open the reader.
struct ReaderSession: Identifiable {
    let id = UUID()
    let manga: Manga
    let chapters: [Chapter]
    let chapter: Chapter
    var startPage: Int = 0
}
