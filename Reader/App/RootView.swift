import SwiftUI

enum AppTab: Hashable {
    case library, browse, favorites, history, settings
}

struct RootView: View {
    @State private var tab: AppTab = .library
    @State private var browsePath = NavigationPath()
    /// Goes up when Browse is opened at its start page, which may open the keyboard.
    @State private var browseVisits = 0
    @AppStorage("legal.accepted") private var accepted = false

    var body: some View {
        TabView(selection: $tab) {
            Tab("Library", systemImage: "books.vertical.fill", value: AppTab.library) {
                NavigationStack { LibraryView() }
            }
            Tab("Browse", systemImage: "safari.fill", value: AppTab.browse) {
                NavigationStack(path: $browsePath) { BrowseView(visits: browseVisits) }
            }
            Tab("Favorites", systemImage: "heart.fill", value: AppTab.favorites) {
                NavigationStack { FavoritesView() }
            }
            Tab("History", systemImage: "clock.fill", value: AppTab.history) {
                NavigationStack { HistoryView() }
            }
            Tab("Settings", systemImage: "gearshape.fill", value: AppTab.settings) {
                NavigationStack { SettingsView() }
            }
        }
        .tabBarMinimizeBehavior(.onScrollDown)
        .onChange(of: tab) { _, new in if new == .browse, browsePath.isEmpty { browseVisits += 1 } }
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
