import SwiftData
import SwiftUI

@main
struct ReaderApp: App {
    var body: some Scene {
        WindowGroup {
            RootView()
                .environment(SourceManager.shared)
        }
        .modelContainer(for: [LibraryEntry.self, ChapterProgress.self])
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
