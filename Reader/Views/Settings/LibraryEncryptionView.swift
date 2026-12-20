import SwiftUI

/// Turn library encryption on or off, and open the 18+ part of an encrypted library after a Face ID unlock.
struct LibraryEncryptionView: View {
    private let vault = Vault.shared
    private let lock = AppLock.shared
    @State private var message: String?
    @State private var askingPin = false
    @State private var pin = ""
    @State private var action: Action?
    @State private var confirmingOff = false

    private enum Action { case enable, unlockAdult }

    var body: some View {
        Form {
            Section {
                if vault.enabled {
                    Label("Library encryption is on", systemImage: "lock.shield.fill").foregroundStyle(.green)
                    if vault.active, !vault.adultLoaded {
                        Label("18+ titles are locked this session", systemImage: "eye.slash").foregroundStyle(.secondary)
                        if lock.hasPasscode {
                            Button("Unlock 18+ Titles…") {
                                action = .unlockAdult
                                pin = ""
                                askingPin = true
                            }
                        }
                    }
                    Button("Turn Off Encryption…", role: .destructive) { confirmingOff = true }
                        .disabled(vault.working || !vault.adultLoaded)
                } else {
                    Button("Encrypt Library…", systemImage: "lock.shield") {
                        if lock.hasPasscode {
                            action = .enable
                            pin = ""
                            askingPin = true
                        } else {
                            run(.enable)
                        }
                    }
                    .disabled(vault.working)
                }
                if vault.working { ProgressView() }
                if let message = message ?? vault.notice {
                    Text(message).font(.footnote).foregroundStyle(.secondary)
                }
            } header: {
                Text("Library")
            } footer: {
                Text("Your library, reading progress and shelves are kept in sealed files instead of a database, and opened in memory only while the app is unlocked. Downloaded pages and saved chapter lists are sealed too. Make an encrypted backup first (Settings › Backup): if the keys are ever lost, a backup is the only way back.")
            }

            Section {
                Label("Everyday titles use a key that background refresh can read, so new-chapter checks keep working while the app is locked.", systemImage: "arrow.triangle.2.circlepath")
                Label(lock.hasPasscode
                      ? "18+ titles use a second key that only your main passcode (or \(lock.biometryName)) releases. The restricted passcode never opens it."
                      : "Without an app passcode, the second key for 18+ titles is stored on the device like the first. Add a passcode to tie it to something only you know.",
                      systemImage: "key")
                Label("Cover and search caches are cleared every time the app locks, since they can name titles in the clear.", systemImage: "trash")
            } header: {
                Text("How It Works")
            } footer: {
                Text("Not covered: files you add to Hardback's Documents folder yourself, and data saved by extensions. Turning encryption on removes the old unencrypted database the next time you open the app.")
            }
        }
        .navigationTitle("Library Encryption")
        .navigationBarTitleDisplayMode(.inline)
        .alert("Enter Your Passcode", isPresented: $askingPin) {
            SecureField("Passcode", text: $pin).keyboardType(.numberPad)
            Button("Continue") {
                if let action { run(action) }
            }
            Button("Cancel", role: .cancel) { pin = "" }
        } message: {
            Text("It protects the key for your 18+ titles.")
        }
        .confirmationDialog("Turn off encryption?", isPresented: $confirmingOff, titleVisibility: .visible) {
            Button("Decrypt Library", role: .destructive) {
                Task {
                    message = await vault.disable()
                    if message == nil { message = "Encryption is off." }
                }
            }
        } message: {
            Text("Your library and downloads return to normal, unencrypted storage.")
        }
    }

    private func run(_ action: Action) {
        let typed = pin
        pin = ""
        switch action {
        case .enable:
            Task {
                message = await vault.enable(pin: lock.hasPasscode ? typed : nil)
                if message == nil { message = "Your library is encrypted. Reopen Hardback once to remove the old copy." }
            }
        case .unlockAdult:
            message = vault.unlockAdult(pin: typed) ? "18+ titles unlocked." : "That didn't unlock them. Check your passcode."
        }
    }
}
