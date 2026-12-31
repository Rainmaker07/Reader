import CryptoKit
import Foundation
import LocalAuthentication
import Observation
import SwiftData
import UIKit

/// Library encryption.
///
/// With it on, the library (titles, covers, saved details, progress and shelves) is not stored in a database on
/// disk. It lives in two sealed snapshot files in Application Support/Vault and is loaded into memory when the app
/// is unlocked:
///
/// - `library.sfw.sealed` holds everyday titles, sealed with a key in the Keychain that background refresh can read.
/// - `library.adult.sealed` holds 18+ titles, sealed with a second key that is released only by your main passcode
///   (or Face ID), so the restricted passcode never opens it. Without an app passcode the second key sits in the
///   Keychain like the first, which keeps the files unreadable outside the app but doesn't separate the two.
///
/// Downloaded pages and chapter lists are sealed with the same keys (`FileVault`).
@MainActor
@Observable
final class Vault {
    static let shared = Vault()

    nonisolated static let enabledKey = "vault.enabled"
    nonisolated static let modeKey = "vault.adultMode"
    nonisolated static let legacyKey = "vault.legacyPending"

    enum AdultMode: String { case device, passcode }

    private(set) var enabled = Vault.isEnabled
    /// True while the library is loaded from its snapshots (the app is unlocked).
    private(set) var active = false
    /// Whether 18+ titles are loaded too.
    private(set) var adultLoaded = false
    private(set) var working = false
    private(set) var notice: String?

    private var sticky: Set<String> = []
    private var observer: NSObjectProtocol?
    private var pending: Task<Void, Never>?
    /// Set by every save of the library, so leaving the app without having changed anything writes nothing.
    nonisolated private static let changes = ChangeFlag()
    /// A background save has taken the changes but may not have written them yet.
    private var savingInBackground = false
    /// Only one save writes the files at a time, and only while the library it read is still the open one.
    nonisolated private static let writer = VaultWriter()

    private init() {
        if enabled { wipeCaches() }
    }

    nonisolated static var isEnabled: Bool { UserDefaults.standard.bool(forKey: enabledKey) }

    var adultMode: AdultMode {
        AdultMode(rawValue: UserDefaults.standard.string(forKey: Self.modeKey) ?? "") ?? .device
    }

    // MARK: Files

    nonisolated static let directory: URL = {
        let url = URL.applicationSupportDirectory.appending(path: "Vault", directoryHint: .isDirectory)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }()

    nonisolated static var sfwFile: URL { directory.appending(path: "library.sfw.sealed") }
    nonisolated static var adultFile: URL { directory.appending(path: "library.adult.sealed") }
    nonisolated static var wrapFile: URL { directory.appending(path: "adult.wrap") }

    // MARK: Pure helpers (tested)

    /// Wraps the adult key with a key made from the passcode: salt + sealed key.
    nonisolated static func wrap(_ key: SymmetricKey, pin: String, rounds: Int = VaultCrypto.passcodeRounds) throws -> Data {
        let salt = VaultCrypto.randomBytes(16)
        let kek = VaultCrypto.stretch(pin, salt: salt, rounds: rounds)
        return salt + (try VaultCrypto.seal(VaultCrypto.bytes(key), with: kek))
    }

    nonisolated static func unwrap(_ blob: Data, pin: String, rounds: Int = VaultCrypto.passcodeRounds) -> SymmetricKey? {
        let bytes = Data(blob)
        guard bytes.count > 16 else { return nil }
        let kek = VaultCrypto.stretch(pin, salt: bytes.subdata(in: 0..<16), rounds: rounds)
        guard let raw = try? VaultCrypto.open(bytes.subdata(in: 16..<bytes.count), with: kek), raw.count == 32 else { return nil }
        return SymmetricKey(data: raw)
    }

    /// Splits the library into everyday and 18+ parts. Anything already known to be adult stays adult.
    nonisolated static func split(_ full: Backup, sticky: Set<String>,
                                  isAdult: (_ sourceId: String, _ manga: Manga?) -> Bool) -> (sfw: Backup, adult: Backup) {
        func manga(_ data: Data?) -> Manga? { data.flatMap { MangaCoder.decode($0) } }
        var sfw = Backup(), adult = Backup()
        sfw.createdAt = full.createdAt
        adult.createdAt = full.createdAt
        for entry in full.entries {
            if sticky.contains(entry.key) || isAdult(entry.sourceId, manga(entry.mangaData)) {
                adult.entries.append(entry)
            } else {
                sfw.entries.append(entry)
            }
        }
        for record in full.progress {
            if sticky.contains(record.mangaKey) || isAdult(record.sourceId, manga(record.mangaData)) {
                adult.progress.append(record)
            } else {
                sfw.progress.append(record)
            }
        }
        var adultFavorites: [Backup.Favorite] = [], sfwFavorites: [Backup.Favorite] = []
        for favorite in full.favorites ?? [] {
            if sticky.contains(favorite.mangaKey) || isAdult(favorite.sourceId, manga(favorite.mangaData)) {
                adultFavorites.append(favorite)
            } else {
                sfwFavorites.append(favorite)
            }
        }
        let titles = full.titles ?? []
        func isAdultTitle(_ title: Backup.Title) -> Bool { sticky.contains(title.key) || isAdult(title.sourceId, manga(title.mangaData)) }
        adult.titles = titles.filter(isAdultTitle)
        sfw.titles = titles.filter { !isAdultTitle($0) }
        // Days name no titles.
        sfw.days = full.days
        adult.favorites = adultFavorites
        sfw.favorites = sfwFavorites
        let usedByAdult = Set(adult.entries.flatMap(\.categoryIds) + adultFavorites.flatMap(\.categoryIds))
        let usedBySfw = Set(sfw.entries.flatMap(\.categoryIds) + sfwFavorites.flatMap(\.categoryIds))
        for category in full.categories {
            let inAdult = usedByAdult.contains(category.id)
            let inSfw = usedBySfw.contains(category.id)
            if inAdult { adult.categories.append(category) }
            if inSfw || !inAdult { sfw.categories.append(category) }
        }
        return (sfw, adult)
    }

    nonisolated static func readSnapshot(_ url: URL, key: SymmetricKey) throws -> Backup {
        let data = try Data(contentsOf: url)
        let plain = try FileVault.open(data, key: key)
        return try JSONDecoder.iso.decode(Backup.self, from: plain)
    }

    nonisolated static func writeSnapshot(_ backup: Backup, to url: URL, adult: Bool, key: SymmetricKey) throws {
        let data = try JSONEncoder.iso.encode(backup)
        try FileVault.seal(data, adult: adult, key: key).write(to: url, options: [.atomic, .completeFileProtectionUnlessOpen])
    }

    // MARK: Launch cleanup

    /// After encryption was turned on, the old unencrypted database is removed at the next launch,
    /// before anything opens it, and only once the sealed copy is confirmed readable.
    nonisolated static func removeLegacyStoreIfNeeded() {
        let defaults = UserDefaults.standard
        guard defaults.bool(forKey: enabledKey), defaults.bool(forKey: legacyKey) else { return }
        guard let raw = VaultKeychain.load(.main),
              (try? readSnapshot(sfwFile, key: SymmetricKey(data: raw))) != nil else { return }
        removeLegacyStore()
        defaults.set(false, forKey: legacyKey)
    }

    nonisolated static func removeLegacyStore() {
        let fm = FileManager.default
        let base = ModelConfiguration(schema: ContainerHost.schema).url
        for suffix in ["", "-wal", "-shm"] {
            try? fm.removeItem(at: URL(fileURLWithPath: base.path(percentEncoded: false) + suffix))
        }
        let support = URL.applicationSupportDirectory
        for name in (try? fm.contentsOfDirectory(atPath: support.path(percentEncoded: false))) ?? [] where name.hasPrefix("default.store") {
            try? fm.removeItem(at: support.appending(path: name))
        }
    }

    // MARK: Unlocking

    private func adultKey(pin: String?, context: LAContext?) -> SymmetricKey? {
        switch adultMode {
        case .device:
            return VaultKeychain.load(.adultDevice).map { SymmetricKey(data: $0) }
        case .passcode:
            if let pin, let blob = try? Data(contentsOf: Self.wrapFile), let key = Self.unwrap(blob, pin: pin) { return key }
            if let context, let raw = VaultKeychain.load(.adultBiometric, context: context) { return SymmetricKey(data: raw) }
            return nil
        }
    }

    /// Loads the library when the app unlocks. `restricted` opens only the everyday part.
    func activate(restricted: Bool, pin: String?, context: LAContext?) {
        guard enabled else { return }
        guard let mainRaw = VaultKeychain.load(.main) else {
            notice = "The encryption key for this library isn't on this device, so it can't be opened. Restore from an encrypted backup."
            return
        }
        let mainKey = SymmetricKey(data: mainRaw)
        let adult = restricted ? nil : adultKey(pin: pin, context: context)
        if active, adult == nil || adultLoaded { return }
        if active { flushNow() }
        do {
            let (container, adultKeys) = try loadContainer(main: mainKey, adult: adult)
            VaultKeys.shared.set(main: mainKey, adult: adult)
            CoverStore.forgetPictures()
            if adult == nil { VaultKeys.shared.clearAdult() }
            sticky.formUnion(adultKeys)
            Self.writer.retire()
            ContainerHost.shared.replace(with: container, inMemory: true)
            active = true
            adultLoaded = adult != nil
            notice = nil
            startObserving()
            refreshAdultSources()
            refreshBiometricItem()
            DownloadManager.shared.reload()
        } catch {
            notice = "The library couldn't be opened (\(error.localizedDescription)). Changes this session won't be saved."
        }
    }

    private func loadContainer(main: SymmetricKey, adult: SymmetricKey?) throws -> (ModelContainer, Set<String>) {
        let sfw = try Self.readSnapshot(Self.sfwFile, key: main)
        var adultBackup: Backup?
        if let adult { adultBackup = try Self.readSnapshot(Self.adultFile, key: adult) }
        let container = try ContainerHost.make(inMemory: true)
        let context = ModelContext(container)
        BackupManager.merge(sfw, into: context)
        var adultKeys: Set<String> = []
        if let adultBackup {
            BackupManager.merge(adultBackup, into: context)
            adultKeys = adultBackup.titleKeys
        }
        try context.save()
        return (container, adultKeys)
    }

    /// Locks the library: saves, drops the 18+ key and swaps in an empty database.
    func deactivate() {
        guard enabled, active else { return }
        flushNow()
        Self.writer.retire()
        active = false
        adultLoaded = false
        VaultKeys.shared.clearAdult()
        if let observer { NotificationCenter.default.removeObserver(observer) }
        observer = nil
        pending?.cancel()
        if let empty = try? ContainerHost.make(inMemory: true) {
            ContainerHost.shared.replace(with: empty, inMemory: true)
        }
        DownloadManager.shared.reload()
        wipeCaches()
    }

    /// Asks for the main passcode to open the 18+ part of a library that was opened without it (for example with Face ID).
    @discardableResult
    func unlockAdult(pin: String) -> Bool {
        guard enabled, !ContentAccess.shared.restricted, AppLock.shared.checkPasscode(pin) else { return false }
        activate(restricted: false, pin: pin, context: nil)
        return adultLoaded
    }

    /// Keeps the 18+ key in memory (without reloading the library) once the main passcode has been typed,
    /// so the passcode can be changed or removed after a Face ID unlock.
    func keepAdultKey(pin: String) {
        guard enabled, active, adultMode == .passcode, !ContentAccess.shared.restricted,
              VaultKeys.shared.key(adult: true) == nil,
              let blob = try? Data(contentsOf: Self.wrapFile), let key = Self.unwrap(blob, pin: pin) else { return }
        VaultKeys.shared.set(adult: key)
    }

    // MARK: Saving

    private func startObserving() {
        guard observer == nil else { return }
        observer = NotificationCenter.default.addObserver(forName: ModelContext.didSave, object: nil, queue: nil) { [weak self] _ in
            // Marked right here on the saving thread: a flush may follow before the main thread gets to the rest.
            Self.changes.raise()
            Task { @MainActor in self?.scheduleFlush() }
        }
    }

    private func scheduleFlush() {
        guard active else { return }
        pending?.cancel()
        pending = Task { [weak self] in
            try? await Task.sleep(for: .seconds(8))
            guard !Task.isCancelled else { return }
            await self?.flushInBackground()
        }
    }

    /// What a save needs, gathered on the main actor so the work itself can happen anywhere.
    private struct SaveJob: Sendable {
        let container: ModelContainer
        let mainKey: SymmetricKey
        /// Nil when the 18+ part isn't open: everything in memory is everyday content then.
        let adultKey: SymmetricKey?
        let sticky: Set<String>
        let adultSources: Set<String>
        let turn: Int
    }

    private func saveJob() -> SaveJob? {
        guard enabled, active, !working, let mainKey = VaultKeys.shared.key(adult: false) else { return nil }
        let container = ContainerHost.shared.container
        if container.mainContext.hasChanges {
            Self.changes.raise()
            try? container.mainContext.save()
        }
        guard Self.changes.lower() || savingInBackground else { return nil }
        let manager = SourceManager.shared
        let adultSources = Set((manager.installed.map(\.info) + manager.sources.map(\.info)).filter(\.isNSFW).map(\.id)).union(KnownAdultSources.ids)
        return SaveJob(container: container, mainKey: mainKey, adultKey: adultLoaded ? VaultKeys.shared.key(adult: true) : nil,
                       sticky: sticky, adultSources: adultSources, turn: Self.writer.turn)
    }

    /// Reads the open library and writes the sealed snapshots. Returns the titles found to be 18+.
    private nonisolated static func run(_ job: SaveJob) throws -> Set<String> {
        try writer.write(turn: job.turn) { () -> Set<String> in
            let full = BackupManager.libraryBackup(ModelContext(job.container))
            guard let adultKey = job.adultKey else {
                // Without the 18+ key the 18+ file stays as it is.
                try writeSnapshot(full, to: sfwFile, adult: false, key: job.mainKey)
                return []
            }
            let parts = split(full, sticky: job.sticky) { sourceId, manga in
                if job.adultSources.contains(sourceId) { return true }
                return manga.map { $0.isNSFW || AdultTags.contains(in: $0.tags) } ?? false
            }
            // Write the 18+ part first: if the second write failed, nothing would be lost from either file.
            try writeSnapshot(parts.adult, to: adultFile, adult: true, key: adultKey)
            try writeSnapshot(parts.sfw, to: sfwFile, adult: false, key: job.mainKey)
            return parts.adult.titleKeys
        } ?? []
    }

    /// Writes the sealed snapshots now, before going on.
    func flushNow() {
        pending?.cancel()
        guard let job = saveJob() else { return }
        do {
            sticky.formUnion(try Self.run(job))
        } catch {
            Self.changes.raise()
            notice = "The library couldn't be saved: \(error.localizedDescription)"
        }
    }

    /// For when the app is only just being left and is still on screen: saves without stalling the animation.
    /// Going to the background saves again with `flushNow`, which finishes before the app can be paused.
    func flushSoon() {
        pending?.cancel()
        Task { await flushInBackground() }
    }

    /// The same save without holding up the interface, used while reading.
    private func flushInBackground() async {
        guard !savingInBackground, let job = saveJob() else { return }
        savingInBackground = true
        defer { savingInBackground = false }
        let result = await Task.detached(priority: .utility) { Result { try Self.run(job) } }.value
        guard active, job.turn == Self.writer.turn else { return }
        switch result {
        case .success(let adult): sticky.formUnion(adult)
        case .failure(let error):
            Self.changes.raise()
            notice = "The library couldn't be saved: \(error.localizedDescription)"
        }
    }

    // MARK: Background refresh

    struct BackgroundSession {
        let container: ModelContainer
        let commit: () -> Void
    }

    /// A library to refresh while the app is closed or locked. When encrypted and locked, only the everyday part opens.
    func backgroundSession() -> BackgroundSession? {
        if !enabled {
            return BackgroundSession(container: ContainerHost.shared.container, commit: {})
        }
        if active {
            return BackgroundSession(container: ContainerHost.shared.container, commit: { [weak self] in self?.flushNow() })
        }
        guard let raw = VaultKeychain.load(.main) else { return nil }
        let key = SymmetricKey(data: raw)
        guard let snapshot = try? Self.readSnapshot(Self.sfwFile, key: key),
              let container = try? ContainerHost.make(inMemory: true) else { return nil }
        let context = ModelContext(container)
        BackupManager.merge(snapshot, into: context)
        try? context.save()
        let turn = Self.writer.turn
        return BackgroundSession(container: container, commit: {
            // Skipped when the app was unlocked during the refresh: the file may hold newer reading progress by now.
            try? Self.writer.write(turn: turn) {
                let backup = BackupManager.libraryBackup(ModelContext(container))
                try Self.writeSnapshot(backup, to: Self.sfwFile, adult: false, key: key)
            }
        })
    }

    // MARK: Keys

    func refreshAdultSources() {
        let ids = SourceManager.shared.installed.map(\.info).filter(\.isNSFW).map(\.id)
        VaultKeys.shared.setAdultSources(Set(ids).union(KnownAdultSources.ids))
        // Which file a title belongs in can depend on this.
        if active { Self.changes.raise() }
    }

    /// Keeps the Face ID copy of the 18+ key in step with the app lock settings.
    func refreshBiometricItem() {
        guard enabled, adultMode == .passcode, let key = VaultKeys.shared.key(adult: true) else { return }
        let lock = AppLock.shared
        if lock.faceIDEnabled, !lock.needsBoth {
            VaultKeychain.save(VaultCrypto.bytes(key), .adultBiometric, biometric: true)
        } else {
            VaultKeychain.delete(.adultBiometric)
        }
    }

    /// Whether the passcode can be changed right now without losing access to 18+ titles.
    var canChangePasscode: Bool { !enabled || adultMode == .device || VaultKeys.shared.key(adult: true) != nil }

    /// The passcode was set or changed: re-wrap the 18+ key with it.
    func passcodeChanged(_ pin: String) {
        guard enabled, let key = VaultKeys.shared.key(adult: true) else { return }
        guard let blob = try? Self.wrap(key, pin: pin), Self.unwrap(blob, pin: pin) != nil,
              (try? blob.write(to: Self.wrapFile, options: [.atomic, .completeFileProtectionUnlessOpen])) != nil else { return }
        UserDefaults.standard.set(AdultMode.passcode.rawValue, forKey: Self.modeKey)
        VaultKeychain.delete(.adultDevice)
        refreshBiometricItem()
    }

    /// The passcode was removed: the 18+ key goes back to the Keychain.
    func passcodeRemoved() {
        guard enabled, let key = VaultKeys.shared.key(adult: true) else { return }
        guard VaultKeychain.save(VaultCrypto.bytes(key), .adultDevice), VaultKeychain.load(.adultDevice) != nil else { return }
        UserDefaults.standard.set(AdultMode.device.rawValue, forKey: Self.modeKey)
        try? FileManager.default.removeItem(at: Self.wrapFile)
        VaultKeychain.delete(.adultBiometric)
    }

    // MARK: Turning it on and off

    /// Encrypts the library. Returns an error message, or nil on success. The old database is removed at the next launch.
    func enable(pin: String?) async -> String? {
        guard !enabled, !working else { return "Library encryption is already on." }
        guard !ContentAccess.shared.restricted else { return "Open Hardback with your main passcode to do this." }
        let lock = AppLock.shared
        if lock.hasPasscode, pin == nil || !lock.checkPasscode(pin ?? "") { return "Enter your passcode to continue." }
        working = true
        defer { working = false }

        let host = ContainerHost.shared
        guard !host.inMemory else { return "The library is already open from another store." }
        try? host.container.mainContext.save()
        let full = BackupManager.libraryBackup(ModelContext(host.container))

        let mainKey = VaultCrypto.newKey()
        let adultKey = VaultCrypto.newKey()
        let mode: AdultMode = lock.hasPasscode ? .passcode : .device

        func undo() {
            VaultKeychain.delete(.main)
            VaultKeychain.delete(.adultDevice)
            VaultKeychain.delete(.adultBiometric)
            for url in [Self.sfwFile, Self.adultFile, Self.wrapFile] { try? FileManager.default.removeItem(at: url) }
        }

        guard VaultKeychain.save(VaultCrypto.bytes(mainKey), .main), VaultKeychain.load(.main) != nil else {
            return "The Keychain wouldn't store the encryption key."
        }
        do {
            if mode == .passcode, let pin {
                let blob = try Self.wrap(adultKey, pin: pin)
                try blob.write(to: Self.wrapFile, options: [.atomic, .completeFileProtectionUnlessOpen])
                guard let check = Self.unwrap(blob, pin: pin), VaultCrypto.bytes(check) == VaultCrypto.bytes(adultKey) else {
                    throw VaultError.corrupt("key check")
                }
            } else {
                guard VaultKeychain.save(VaultCrypto.bytes(adultKey), .adultDevice), VaultKeychain.load(.adultDevice) != nil else {
                    throw VaultError.unavailable("The Keychain wouldn't store the encryption key.")
                }
            }
            let parts = Self.split(full, sticky: []) { ContentAccess.shared.isAdult(sourceId: $0, manga: $1) }
            try Self.writeSnapshot(parts.sfw, to: Self.sfwFile, adult: false, key: mainKey)
            try Self.writeSnapshot(parts.adult, to: Self.adultFile, adult: true, key: adultKey)
            // Read both back before trusting them.
            let sfwBack = try Self.readSnapshot(Self.sfwFile, key: mainKey)
            let adultBack = try Self.readSnapshot(Self.adultFile, key: adultKey)
            guard sfwBack.entries.count == parts.sfw.entries.count, adultBack.entries.count == parts.adult.entries.count,
                  sfwBack.progress.count == parts.sfw.progress.count, adultBack.progress.count == parts.adult.progress.count,
                  sfwBack.favorites?.count == parts.sfw.favorites?.count,
                  adultBack.favorites?.count == parts.adult.favorites?.count,
                  sfwBack.titles?.count == parts.sfw.titles?.count, adultBack.titles?.count == parts.adult.titles?.count,
                  sfwBack.days?.count == parts.sfw.days?.count else {
                throw VaultError.corrupt("verification")
            }
            let container = try ContainerHost.make(inMemory: true)
            let adultKeys = parts.adult.titleKeys
            let context = ModelContext(container)
            BackupManager.merge(full, into: context)
            try context.save()

            let defaults = UserDefaults.standard
            defaults.set(mode.rawValue, forKey: Self.modeKey)
            defaults.set(true, forKey: Self.legacyKey)
            defaults.set(true, forKey: Self.enabledKey)
            enabled = true
            sticky = adultKeys
            VaultKeys.shared.set(main: mainKey, adult: adultKey)
            host.replace(with: container, inMemory: true)
            active = true
            adultLoaded = true
            notice = nil
            startObserving()
            refreshAdultSources()
            refreshBiometricItem()
        } catch {
            undo()
            return "Couldn't turn on encryption: \(error.localizedDescription). Nothing was changed."
        }
        wipeCaches()
        ChapterCache.removeAll()
        CoverStore.removeAll()
        TranslationStore.removeAll()
        Task { await DownloadManager.shared.reseal(encrypt: true) }
        return nil
    }

    /// Decrypts the library back into a normal database. Returns an error message, or nil on success.
    func disable() async -> String? {
        guard enabled, active, !working else { return "Unlock the library first." }
        guard adultLoaded else { return "Open Hardback with your main passcode to turn this off, so your 18+ titles can be restored too." }
        guard !UserDefaults.standard.bool(forKey: Self.legacyKey) else {
            return "Close and reopen Hardback once first, then try again."
        }
        working = true
        defer { working = false }
        let host = ContainerHost.shared
        // What hasn't been saved yet belongs in the new database too.
        try? host.container.mainContext.save()
        let full = BackupManager.libraryBackup(ModelContext(host.container))
        let disk: ModelContainer
        do {
            disk = try ContainerHost.make(inMemory: false)
            let context = ModelContext(disk)
            BackupManager.merge(full, into: context)
            try context.save()
            let check = BackupManager.libraryBackup(ModelContext(disk))
            guard check.entries.count >= full.entries.count, check.progress.count >= full.progress.count,
                  (check.favorites ?? []).count >= (full.favorites ?? []).count,
                  (check.titles ?? []).count >= (full.titles ?? []).count, (check.days ?? []).count >= (full.days ?? []).count else {
                throw VaultError.corrupt("verification")
            }
        } catch {
            return "Couldn't turn off encryption: \(error.localizedDescription). Nothing was changed."
        }
        await DownloadManager.shared.reseal(encrypt: false)
        ChapterCache.removeAll()
        CoverStore.removeAll()
        TranslationStore.removeAll()
        if let observer { NotificationCenter.default.removeObserver(observer) }
        observer = nil
        pending?.cancel()
        Self.writer.retire()
        UserDefaults.standard.set(false, forKey: Self.enabledKey)
        enabled = false
        active = false
        adultLoaded = false
        sticky = []
        VaultKeychain.delete(.main)
        VaultKeychain.delete(.adultDevice)
        VaultKeychain.delete(.adultBiometric)
        for url in [Self.sfwFile, Self.adultFile, Self.wrapFile] { try? FileManager.default.removeItem(at: url) }
        VaultKeys.shared.clearAll()
        host.replace(with: disk, inMemory: false)
        DownloadManager.shared.reload()
        return nil
    }

    // MARK: Downloads

    /// How to seal a downloaded file for this title. Nil means the library isn't encrypted.
    func sealing(for manga: Manga) throws -> FileVault.Sealing? {
        guard enabled else { return nil }
        let adult = ContentAccess.shared.isAdult(sourceId: manga.sourceId, manga: manga)
        // Everyday titles can also be fetched in the background while the app is locked, like the refresh does.
        let key = VaultKeys.shared.key(adult: adult) ?? (adult ? nil : VaultKeychain.load(.main).map { SymmetricKey(data: $0) })
        guard let key else {
            throw SourceError(adult
                ? "Open Hardback with your main passcode to download this title."
                : "Unlock Hardback to download this title.")
        }
        return FileVault.Sealing(adult: adult, key: key)
    }

    // MARK: Caches

    /// Cached covers and search results can name 18+ titles in the clear, so they are emptied whenever the library locks.
    func wipeCaches() {
        URLCache.shared.removeAllCachedResponses()
        HTTP.session.configuration.urlCache?.removeAllCachedResponses()
        MangaCoder.clear()
        CoverStore.forgetPictures()
        TranslationStore.forget()
        FavoriteCovers.forget()
        try? FileManager.default.removeItem(at: LocalSource.coverCache)
        Task {
            await SearchCache.shared.clear()
            await ImageLoader.shared.clearMemory()
        }
    }
}

extension Backup {
    /// The keys of every title it says something about.
    var titleKeys: Set<String> {
        Set(entries.map(\.key)).union(progress.map(\.mangaKey)).union((favorites ?? []).map(\.mangaKey))
            .union((titles ?? []).map(\.key))
    }
}

/// Remembers, from any thread, that something changed.
final class ChangeFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var raised = false

    func raise() { lock.withLock { raised = true } }

    /// Takes the flag down and says whether it was up.
    func lower() -> Bool {
        lock.withLock {
            defer { raised = false }
            return raised
        }
    }
}

/// Keeps saves of the library files in order.
///
/// Every time the library is opened, locked or replaced its "turn" ends, and a save that belongs to an earlier
/// turn no longer writes: its data could be older than what is in the files.
final class VaultWriter: @unchecked Sendable {
    private let lock = NSLock()
    private let writing = NSLock()
    private var current = 0

    var turn: Int { lock.withLock { current } }

    /// Ends the current turn, after any save in progress.
    func retire() {
        writing.withLock { lock.withLock { current += 1 } }
    }

    /// Runs `body` unless its turn is over. Returns nil when it was skipped.
    @discardableResult
    func write<T>(turn: Int, _ body: () throws -> T) rethrows -> T? {
        try writing.withLock {
            guard turn == self.turn else { return nil }
            return try body()
        }
    }
}
