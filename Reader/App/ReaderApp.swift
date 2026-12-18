import SwiftData
import SwiftUI

@main
struct ReaderApp: App {
    @Environment(\.scenePhase) private var scenePhase

    /// One container shared by the UI and the background refresh task.
    static let container: ModelContainer = {
        let schema = Schema([LibraryEntry.self, ChapterProgress.self, LibraryCategory.self])
        do {
            return try ModelContainer(for: schema)
        } catch {
            fatalError("Could not open the library database: \(error)")
        }
    }()

    init() {
        BackgroundRefresh.register(container: Self.container)
    }

    var body: some Scene {
        WindowGroup {
            RootView()
                .environment(SourceManager.shared)
        }
        .modelContainer(Self.container)
        .onChange(of: scenePhase) { _, phase in
            if phase == .background { BackgroundRefresh.schedule() }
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
