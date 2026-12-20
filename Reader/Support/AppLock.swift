import CryptoKit
import LocalAuthentication
import Observation
import Security
import SwiftUI
import UIKit

/// Stores passcodes as salted, repeatedly hashed values in the Keychain (never the passcode itself).
/// There are two slots: the main passcode opens everything, the restricted one opens the app without adult content.
enum PasscodeStore {
    enum Slot: String {
        case full = "passcode"
        case restricted = "passcode.restricted"
    }

    private static let service = "io.github.rainmaker07.reader.lock"

    private static func hash(_ pin: String, salt: Data) -> Data {
        var digest = Data(SHA256.hash(data: salt + Data(pin.utf8)))
        for _ in 0..<20_000 { digest = Data(SHA256.hash(data: digest + salt)) }
        return digest
    }

    private static func query(_ slot: Slot) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: slot.rawValue]
    }

    static func has(_ slot: Slot) -> Bool {
        var q = query(slot)
        q[kSecReturnData as String] = false
        return SecItemCopyMatching(q as CFDictionary, nil) == errSecSuccess
    }

    /// Whether the main passcode is set.
    static var exists: Bool { has(.full) }

    @discardableResult
    static func set(_ pin: String, slot: Slot = .full) -> Bool {
        var salt = Data(count: 16)
        let status = salt.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, 16, $0.baseAddress!) }
        guard status == errSecSuccess else { return false }
        SecItemDelete(query(slot) as CFDictionary)
        var q = query(slot)
        q[kSecValueData as String] = salt + hash(pin, salt: salt)
        q[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        return SecItemAdd(q as CFDictionary, nil) == errSecSuccess
    }

    static func verify(_ pin: String, slot: Slot = .full) -> Bool {
        var q = query(slot)
        q[kSecReturnData as String] = true
        var item: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &item) == errSecSuccess, let data = item as? Data, data.count == 48 else { return false }
        let salt = data.prefix(16)
        return hash(pin, salt: Data(salt)) == data.suffix(32)
    }

    static func remove(_ slot: Slot = .full) { SecItemDelete(query(slot) as CFDictionary) }
}

/// Locks the app behind Face ID, a passcode, or both.
///
/// - Face ID only / passcode only: that one unlocks the app.
/// - Both turned on, mode "either": either one unlocks it.
/// - Both turned on, mode "both": Face ID first, then the passcode.
///
/// A second, restricted passcode can be added. It opens the app with adult content hidden (`ContentAccess`);
/// the main passcode and Face ID open everything.
@MainActor
@Observable
final class AppLock {
    static let shared = AppLock()

    enum State { case unlocked, covered, locked }
    enum Stage { case biometric, passcode }
    enum Mode: String, CaseIterable, Identifiable {
        case either, both
        var id: String { rawValue }
    }

    static let faceIDKey = "lock.faceID"
    static let modeKey = "lock.mode"
    static let delayKey = "lock.delay"
    private static let lengthKey = "lock.passcodeLength"
    private static let failedKey = "lock.failed"
    private static let untilKey = "lock.until"

    private(set) var state: State = .unlocked
    private(set) var stage: Stage = .biometric
    private(set) var message: String?
    private(set) var hasPasscode = PasscodeStore.exists
    private(set) var hasRestrictedPasscode = PasscodeStore.has(.restricted)
    private(set) var authenticating = false

    private var window: UIWindow?
    private var authContext: LAContext?
    private var launched = false
    private var leftAt = Date.now
    private var wentToBackground = false

    private init() {
        if isConfigured { state = .locked; stage = faceIDEnabled ? .biometric : .passcode }
    }

    // MARK: Settings

    var faceIDEnabled: Bool { UserDefaults.standard.bool(forKey: Self.faceIDKey) }
    var mode: Mode { Mode(rawValue: UserDefaults.standard.string(forKey: Self.modeKey) ?? "") ?? .either }
    /// Seconds the app may stay in the background before it locks again.
    var delay: TimeInterval {
        UserDefaults.standard.object(forKey: Self.delayKey) as? Double ?? 60
    }
    var passcodeLength: Int { UserDefaults.standard.object(forKey: Self.lengthKey) as? Int ?? 6 }
    var isConfigured: Bool { faceIDEnabled || hasPasscode }
    var needsBoth: Bool { faceIDEnabled && hasPasscode && mode == .both }

    var biometryName: String {
        let context = LAContext()
        _ = context.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: nil)
        switch context.biometryType {
        case .faceID: return "Face ID"
        case .touchID: return "Touch ID"
        case .opticID: return "Optic ID"
        default: return "Face ID"
        }
    }

    var showsKeypad: Bool { hasPasscode && (stage == .passcode || !needsBoth) }
    var showsBiometricButton: Bool { faceIDEnabled && stage == .biometric }

    /// Turns Face ID on after one successful check, so you can't lock yourself out. Returns an error message on failure.
    func enableFaceID() async -> String? {
        let context = LAContext()
        var error: NSError?
        guard context.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: &error) else {
            return error?.localizedDescription ?? "\(biometryName) isn't available on this device."
        }
        guard await evaluate(reason: "Turn on \(biometryName) for Hardback") else { return "\(biometryName) didn't recognise you." }
        UserDefaults.standard.set(true, forKey: Self.faceIDKey)
        Vault.shared.refreshBiometricItem()
        return nil
    }

    func disableFaceID() {
        UserDefaults.standard.set(false, forKey: Self.faceIDKey)
        Vault.shared.refreshBiometricItem()
    }

    func setPasscode(_ pin: String) -> Bool {
        // The restricted passcode must be as long as the main one (the keypad submits at that length)
        // and must differ from it, so a new main passcode that breaks either rule replaces it.
        if hasRestrictedPasscode, pin.count != passcodeLength || PasscodeStore.verify(pin, slot: .restricted) {
            removeRestrictedPasscode()
        }
        // With library encryption on, the 18+ key must be re-wrapped with the new passcode, so it has to be open.
        guard Vault.shared.canChangePasscode else { return false }
        guard PasscodeStore.set(pin) else { return false }
        UserDefaults.standard.set(pin.count, forKey: Self.lengthKey)
        hasPasscode = true
        Vault.shared.passcodeChanged(pin)
        return true
    }

    func removePasscode() {
        guard Vault.shared.canChangePasscode else { return }
        Vault.shared.passcodeRemoved()
        PasscodeStore.remove()
        removeRestrictedPasscode()
        hasPasscode = false
        if !faceIDEnabled { ContentAccess.shared.setRestricted(false) }
    }

    func checkPasscode(_ pin: String) -> Bool { PasscodeStore.verify(pin) }

    /// Sets the restricted passcode. Fails when it equals the main one.
    func setRestrictedPasscode(_ pin: String) -> Bool {
        guard hasPasscode, pin.count == passcodeLength, !PasscodeStore.verify(pin) else { return false }
        guard PasscodeStore.set(pin, slot: .restricted) else { return false }
        hasRestrictedPasscode = true
        return true
    }

    func removeRestrictedPasscode() {
        PasscodeStore.remove(.restricted)
        hasRestrictedPasscode = false
    }

    func checkRestrictedPasscode(_ pin: String) -> Bool { PasscodeStore.verify(pin, slot: .restricted) }

    // MARK: Lifecycle

    /// Shows the lock window for the launch lock. Call once the scene exists.
    func launch() {
        // The interface is rebuilt whenever the library swaps databases, so this must only run once.
        guard !launched else { return }
        launched = true
        guard isConfigured else {
            ContentAccess.shared.setRestricted(false)
            Vault.shared.activate(restricted: false, pin: nil, context: nil)
            return
        }
        if state == .unlocked { lock() } else { apply() }
    }

    func phaseChanged(_ phase: ScenePhase) {
        guard isConfigured else {
            ContentAccess.shared.setRestricted(false)
            Vault.shared.activate(restricted: false, pin: nil, context: nil)
            if state != .unlocked { setState(.unlocked) }
            return
        }
        switch phase {
        case .inactive:
            if state == .unlocked, !authenticating {
                leftAt = .now
                wentToBackground = false
                setState(.covered)
            }
        case .background:
            if state == .unlocked, !authenticating {
                leftAt = .now
                setState(.covered)
            }
            wentToBackground = true
        case .active:
            if state == .covered {
                if wentToBackground, Date.now.timeIntervalSince(leftAt) >= delay { lock() } else { setState(.unlocked) }
            } else if state == .locked {
                apply()
            }
        @unknown default:
            break
        }
    }

    private func lock() {
        Vault.shared.deactivate()
        authContext = nil
        message = nil
        stage = faceIDEnabled ? .biometric : .passcode
        setState(.locked)
    }

    private func setState(_ new: State) {
        state = new
        apply()
    }

    private func apply() {
        if state == .unlocked {
            window?.isHidden = true
            window = nil
            return
        }
        guard window == nil else { return }
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        guard let scene = scenes.first(where: { $0.activationState == .foregroundActive }) ?? scenes.first else { return }
        let window = UIWindow(windowScene: scene)
        window.windowLevel = .alert + 2
        let host = UIHostingController(rootView: LockView(lock: self))
        host.view.backgroundColor = .clear
        window.rootViewController = host
        window.makeKeyAndVisible()
        self.window = window
    }

    // MARK: Unlocking

    func attemptBiometric() async {
        guard state == .locked, stage == .biometric, faceIDEnabled, !authenticating else { return }
        if await evaluate(reason: "Unlock Hardback") {
            message = nil
            if needsBoth {
                stage = .passcode
            } else {
                ContentAccess.shared.setRestricted(false)
                Vault.shared.activate(restricted: false, pin: nil, context: authContext)
                setState(.unlocked)
            }
        } else {
            message = "\(biometryName) didn't work. Try again\(showsKeypad ? " or enter your passcode" : "")."
        }
    }

    /// How long the keypad is locked after too many wrong tries.
    var lockoutRemaining: TimeInterval {
        max(0, (UserDefaults.standard.object(forKey: Self.untilKey) as? Date)?.timeIntervalSinceNow ?? 0)
    }

    /// Checks a typed passcode. Returns whether it was right. The main passcode opens everything;
    /// the restricted one opens the app with adult content hidden.
    func submit(_ pin: String) -> Bool {
        guard state == .locked, lockoutRemaining == 0 else { return false }
        var restricted: Bool?
        if PasscodeStore.verify(pin) {
            restricted = false
        } else if hasRestrictedPasscode, PasscodeStore.verify(pin, slot: .restricted) {
            restricted = true
        }
        if let restricted {
            UserDefaults.standard.removeObject(forKey: Self.failedKey)
            UserDefaults.standard.removeObject(forKey: Self.untilKey)
            message = nil
            ContentAccess.shared.setRestricted(restricted)
            Vault.shared.activate(restricted: restricted, pin: restricted ? nil : pin, context: nil)
            setState(.unlocked)
            return true
        }
        let failed = UserDefaults.standard.integer(forKey: Self.failedKey) + 1
        UserDefaults.standard.set(failed, forKey: Self.failedKey)
        if failed >= 5 {
            let wait = min(900, 30 * pow(2, Double(failed - 5)))
            UserDefaults.standard.set(Date.now.addingTimeInterval(wait), forKey: Self.untilKey)
            message = "Too many tries."
        } else {
            message = "Wrong passcode."
        }
        return false
    }

    /// Face ID, falling back to the device passcode when biometrics are unavailable or locked out.
    private func evaluate(reason: String) async -> Bool {
        authenticating = true
        defer { authenticating = false }
        let context = LAContext()
        context.localizedFallbackTitle = ""
        var error: NSError?
        if context.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: &error) {
            if (try? await context.evaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, localizedReason: reason)) == true {
                authContext = context
                return true
            }
            // Locked out after failed scans: let the device passcode take over so you can't get stuck.
            guard LAContext().canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: &error) == false else { return false }
        }
        let fallback = LAContext()
        let ok = (try? await fallback.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason)) ?? false
        if ok { authContext = fallback }
        return ok
    }
}
