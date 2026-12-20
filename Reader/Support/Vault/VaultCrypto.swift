import CommonCrypto
import CryptoKit
import Foundation
import LocalAuthentication
import Security

enum VaultError: LocalizedError {
    case locked
    case corrupt(String)
    case unavailable(String)

    var errorDescription: String? {
        switch self {
        case .locked: "That part of the library is locked."
        case .corrupt(let detail): "Encrypted data couldn't be read (\(detail))."
        case .unavailable(let detail): detail
        }
    }
}

/// AES-GCM sealing and key stretching. Everything encrypted by Reader goes through here.
enum VaultCrypto {
    static func newKey() -> SymmetricKey { SymmetricKey(size: .bits256) }

    static func bytes(_ key: SymmetricKey) -> Data { key.withUnsafeBytes { Data($0) } }

    static func randomBytes(_ count: Int) -> Data {
        var data = Data(count: count)
        _ = data.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, count, $0.baseAddress!) }
        return data
    }

    /// Nonce + ciphertext + tag in one blob.
    static func seal(_ data: Data, with key: SymmetricKey) throws -> Data {
        guard let combined = try AES.GCM.seal(data, using: key).combined else { throw VaultError.corrupt("seal") }
        return combined
    }

    static func open(_ blob: Data, with key: SymmetricKey) throws -> Data {
        do {
            return try AES.GCM.open(try AES.GCM.SealedBox(combined: blob), using: key)
        } catch {
            throw VaultError.corrupt("wrong key or damaged file")
        }
    }

    /// PBKDF2 (HMAC-SHA256): turns a passcode or password into a key.
    static func stretch(_ secret: String, salt: Data, rounds: Int) -> SymmetricKey {
        var derived = Data(count: 32)
        let status = derived.withUnsafeMutableBytes { out in
            salt.withUnsafeBytes { saltBytes in
                CCKeyDerivationPBKDF(
                    CCPBKDFAlgorithm(kCCPBKDF2), secret, secret.utf8.count,
                    saltBytes.bindMemory(to: UInt8.self).baseAddress, salt.count,
                    CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256), UInt32(rounds),
                    out.bindMemory(to: UInt8.self).baseAddress, 32)
            }
        }
        // A failure here yields a random key, so nothing can be opened with it (never a weak one).
        return status == Int32(kCCSuccess) ? SymmetricKey(data: derived) : newKey()
    }

    static let passcodeRounds = 250_000
}

/// Files sealed by Reader (downloaded pages, snapshots): a short header, then the AES-GCM blob.
/// Files without the header are plain and pass through untouched, so old and new files can live side by side.
enum FileVault {
    private static let magic = Data("RDRVLT1".utf8)

    /// How to seal a file: with the adult key or the main one.
    struct Sealing: Sendable {
        var adult: Bool
        var key: SymmetricKey
    }

    static func isSealed(_ data: Data) -> Bool {
        data.count > magic.count + 1 && data.prefix(magic.count) == magic
    }

    static func seal(_ data: Data, adult: Bool, key: SymmetricKey) throws -> Data {
        var out = magic
        out.append(adult ? 0x41 : 0x53)
        out.append(try VaultCrypto.seal(data, with: key))
        return out
    }

    /// Opens a sealed blob with a given key (used to check files right after writing them).
    static func open(_ data: Data, key: SymmetricKey) throws -> Data {
        guard isSealed(data) else { throw VaultError.corrupt("not sealed") }
        return try VaultCrypto.open(Data(data.dropFirst(magic.count + 1)), with: key)
    }

    /// Plain data comes back as is; sealed data is opened with whichever key its header names.
    static func unseal(_ data: Data) throws -> Data {
        guard isSealed(data) else { return data }
        let adult = data[data.startIndex + magic.count] == 0x41
        guard let key = VaultKeys.shared.key(adult: adult) else { throw VaultError.locked }
        return try VaultCrypto.open(Data(data.dropFirst(magic.count + 1)), with: key)
    }

    static func read(_ url: URL) throws -> Data {
        let data = try Data(contentsOf: url, options: .alwaysMapped)
        return isSealed(data) ? try unseal(data) : data
    }

    static func write(_ data: Data, to url: URL, sealing: Sealing?) throws {
        let out = try sealing.map { try seal(data, adult: $0.adult, key: $0.key) } ?? data
        try out.write(to: url, options: [.atomic, .completeFileProtectionUnlessOpen])
    }
}

/// The keys currently available to this process (readable from any thread).
final class VaultKeys: @unchecked Sendable {
    static let shared = VaultKeys()

    private let lock = NSLock()
    private var main: SymmetricKey?
    private var adult: SymmetricKey?
    private var adultSourceIds: Set<String> = []

    /// Whether a source counts as adult (kept here so file code on any thread can ask).
    func isAdultSource(_ id: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return adultSourceIds.contains(id)
    }

    func setAdultSources(_ ids: Set<String>) {
        lock.lock()
        adultSourceIds = ids
        lock.unlock()
    }

    func key(adult wantsAdult: Bool) -> SymmetricKey? {
        lock.lock()
        defer { lock.unlock() }
        return wantsAdult ? adult : main
    }

    func set(main: SymmetricKey? = nil, adult: SymmetricKey? = nil) {
        lock.lock()
        if let main { self.main = main }
        if let adult { self.adult = adult }
        lock.unlock()
    }

    func clearAdult() {
        lock.lock()
        adult = nil
        lock.unlock()
    }

    func clearAll() {
        lock.lock()
        main = nil
        adult = nil
        lock.unlock()
    }
}

/// Keys kept in the iOS Keychain.
enum VaultKeychain {
    private static let service = "io.github.rainmaker07.reader.vault"

    enum Account: String {
        /// Key for ordinary titles. Readable any time after the first unlock (background refresh needs it).
        case main = "key.main"
        /// Key for adult titles when no app passcode protects it.
        case adultDevice = "key.adult.device"
        /// Key for adult titles, released by Face ID or the device passcode (a convenience next to the passcode).
        case adultBiometric = "key.adult.biometric"
    }

    private static func query(_ account: Account) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
         kSecAttrAccount as String: account.rawValue]
    }

    @discardableResult
    static func save(_ key: Data, _ account: Account, biometric: Bool = false) -> Bool {
        delete(account)
        var q = query(account)
        q[kSecValueData as String] = key
        if biometric {
            guard let access = SecAccessControlCreateWithFlags(
                nil, kSecAttrAccessibleWhenPasscodeSetThisDeviceOnly, .userPresence, nil) else { return false }
            q[kSecAttrAccessControl as String] = access
        } else {
            // Not "this device only": the key then travels in encrypted device backups, so a restored library still opens.
            q[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        }
        return SecItemAdd(q as CFDictionary, nil) == errSecSuccess
    }

    static func load(_ account: Account, context: LAContext? = nil) -> Data? {
        var q = query(account)
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        if let context { q[kSecUseAuthenticationContext as String] = context }
        var item: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &item) == errSecSuccess else { return nil }
        return item as? Data
    }

    static func delete(_ account: Account) {
        SecItemDelete(query(account) as CFDictionary)
    }
}
