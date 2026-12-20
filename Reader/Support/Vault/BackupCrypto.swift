import CryptoKit
import Foundation

/// Password protection for backup files: PBKDF2 stretches the password, AES-GCM seals the JSON.
enum BackupCrypto {
    private static let magic = Data("RDRBKP1".utf8)
    private static let saltSize = 16

    static func isEncrypted(_ data: Data) -> Bool {
        data.count > magic.count + saltSize && Data(data.prefix(magic.count)) == magic
    }

    static func encrypt(_ data: Data, password: String, rounds: Int = VaultCrypto.passcodeRounds) throws -> Data {
        let salt = VaultCrypto.randomBytes(saltSize)
        let key = VaultCrypto.stretch(password, salt: salt, rounds: rounds)
        var out = magic
        out.append(salt)
        out.append(try VaultCrypto.seal(data, with: key))
        return out
    }

    static func decrypt(_ data: Data, password: String, rounds: Int = VaultCrypto.passcodeRounds) throws -> Data {
        guard isEncrypted(data) else { throw VaultError.corrupt("not an encrypted backup") }
        let bytes = Data(data)
        let salt = bytes.subdata(in: magic.count..<(magic.count + saltSize))
        let body = bytes.subdata(in: (magic.count + saltSize)..<bytes.count)
        let key = VaultCrypto.stretch(password, salt: salt, rounds: rounds)
        do {
            return try VaultCrypto.open(body, with: key)
        } catch {
            throw VaultError.unavailable("Wrong password, or the backup is damaged.")
        }
    }
}
