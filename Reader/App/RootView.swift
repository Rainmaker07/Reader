import SwiftUI

enum AppTab: Hashable {
    case library, browse, history, settings, search
}

struct RootView: View {
    @State private var tab: AppTab = .library
    @AppStorage("legal.accepted") private var accepted = false

    var body: some View {
        TabView(selection: $tab) {
            Tab("Library", systemImage: "books.vertical.fill", value: AppTab.library) {
                NavigationStack { LibraryView() }
            }
            Tab("Browse", systemImage: "safari.fill", value: AppTab.browse) {
                NavigationStack { BrowseView() }
            }
            Tab("History", systemImage: "clock.fill", value: AppTab.history) {
                NavigationStack { HistoryView() }
            }
            Tab("Settings", systemImage: "gearshape.fill", value: AppTab.settings) {
                NavigationStack { SettingsView() }
            }
            Tab("Search", systemImage: "magnifyingglass", value: AppTab.search) {
                NavigationStack { GlobalSearchView() }
            }
        }
        .tabBarMinimizeBehavior(.onScrollDown)
        .overlay {
            // Hides the app until the lock window is up, so nothing flashes at launch.
            if AppLock.shared.state != .unlocked { Color(.systemBackground).ignoresSafeArea() }
        }
        .task { AppLock.shared.launch() }
        .sheet(isPresented: Binding(get: { !accepted }, set: { _ in })) {
            WelcomeNotice { accepted = true }
        }
    }
}

/// Shared navigation destinations for manga detail pages.
struct MangaNavigation: ViewModifier {
    func body(content: Content) -> some View {
        content.navigationDestination(for: Manga.self) { manga in
            MangaDetailView(manga: manga)
        }
    }
}

extension View {
    func mangaNavigation() -> some View { modifier(MangaNavigation()) }
}
