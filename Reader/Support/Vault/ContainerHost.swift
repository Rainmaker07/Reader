import Foundation
import Observation
import SwiftData

/// Owns the library database the UI and background refresh use.
///
/// Without library encryption this is the usual on-disk store. With it, the database lives only in memory
/// and is rebuilt from encrypted snapshot files when the app is unlocked (`Vault`); locking swaps in an empty one.
@MainActor
@Observable
final class ContainerHost {
    static let shared = ContainerHost()
    nonisolated static let schema = Schema([LibraryEntry.self, ChapterProgress.self, LibraryCategory.self, FavoriteChapter.self,
                                            TitleSettings.self, ReadingDay.self])

    private(set) var container: ModelContainer
    /// Changes whenever the container is replaced, so the interface rebuilds against the new one.
    private(set) var generation = 0
    private(set) var inMemory: Bool

    private init() {
        Vault.removeLegacyStoreIfNeeded()
        if Vault.isEnabled {
            container = (try? Self.make(inMemory: true)) ?? Self.fallback()
            inMemory = true
        } else {
            do {
                container = try ModelContainer(for: Self.schema)
            } catch {
                fatalError("Could not open the library database: \(error)")
            }
            inMemory = false
        }
    }

    nonisolated static func make(inMemory: Bool) throws -> ModelContainer {
        if inMemory {
            return try ModelContainer(for: schema, configurations: ModelConfiguration(schema: schema, isStoredInMemoryOnly: true))
        }
        return try ModelContainer(for: schema)
    }

    private static func fallback() -> ModelContainer {
        do {
            return try ModelContainer(for: schema, configurations: ModelConfiguration(schema: schema, isStoredInMemoryOnly: true))
        } catch {
            fatalError("Could not create a library: \(error)")
        }
    }

    func replace(with new: ModelContainer, inMemory: Bool) {
        container = new
        self.inMemory = inMemory
        generation += 1
    }
}
