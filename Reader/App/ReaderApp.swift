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
                // Downloads that were still waiting when the app was closed go on.
                .task { _ = DownloadManager.shared }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .background { BackgroundRefresh.schedule() }
            if phase == .inactive { Vault.shared.flushSoon() }
            if phase == .background { Vault.shared.flushNow() }
            AppLock.shared.phaseChanged(phase)
        }
    }
}

/// Everything needed to open the reader.
struct ReaderSession: Identifiable {
    let id = UUID()
    var manga: Manga
    var chapters: [Chapter]
    let chapter: Chapter
    var startPage: Int = 0
    /// Set when opened from the favorites: all of them, in the order they were on screen, and the place of this one.
    var queue: [ReaderStop] = []
    var queueIndex: Int = 0
}

/// A favorite chapter the reader can go on to.
struct ReaderStop: Sendable {
    let manga: Manga
    let chapter: Chapter
    var key: String { "\(manga.key)|\(chapter.id)" }
}
