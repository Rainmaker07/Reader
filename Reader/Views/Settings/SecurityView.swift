import SwiftUI

/// Set up Face ID and the passcode, and choose how they work together.
struct SecurityView: View {
    private let lock = AppLock.shared
    @AppStorage(AppLock.faceIDKey) private var faceID = false
    @AppStorage(AppLock.modeKey) private var mode: AppLock.Mode = .either
    @AppStorage(AppLock.delayKey) private var delay = 60.0
    @State private var error: String?
    @State private var passcodeFlow: PasscodeSetupView.Flow?

    private var bothOn: Bool { faceID && lock.hasPasscode }

    var body: some View {
        Form {
            Section {
                Toggle(lock.biometryName, isOn: Binding(
                    get: { faceID },
                    set: { on in
                        if on {
                            Task { error = await lock.enableFaceID() }
                        } else {
                            lock.disableFaceID()
                            error = nil
                        }
                    }))
                if lock.hasPasscode {
                    Button("Change Passcode") { passcodeFlow = .change }
                    Button("Remove Passcode", role: .destructive) { passcodeFlow = .remove }
                } else {
                    Button("Set Passcode…") { passcodeFlow = .set }
                }
                if let error { Text(error).font(.footnote).foregroundStyle(.red) }
            } header: {
                Text("Unlock With")
            } footer: {
                Text(lock.isConfigured ? "Hardback locks when you leave it." : "Turn on one or both to lock the app.")
            }

            if lock.hasPasscode {
                Section {
                    if lock.hasRestrictedPasscode {
                        Button("Change Restricted Passcode") { passcodeFlow = .changeRestricted }
                        Button("Remove Restricted Passcode", role: .destructive) { passcodeFlow = .removeRestricted }
                    } else {
                        Button("Set Restricted Passcode…") { passcodeFlow = .setRestricted }
                    }
                } header: {
                    Text("Restricted Passcode")
                } footer: {
                    Text("A second passcode that opens Hardback with 18+ content hidden: adult extensions, library titles, history and downloads stay out of sight, and so do the settings that could undo this. Your main passcode opens everything, and so does \(lock.biometryName) unless \"Both required\" is on, where the passcode you type decides. It must be different from the main one and the same length.")
                }
            }

            if bothOn {
                Section {
                    Picker("How They Work", selection: $mode) {
                        Text("Either one").tag(AppLock.Mode.either)
                        Text("Both required").tag(AppLock.Mode.both)
                    }
                    .pickerStyle(.inline)
                    .labelsHidden()
                } header: {
                    Text("When Both Are On")
                } footer: {
                    Text(mode == .either
                         ? "\(lock.biometryName) or your passcode opens the app."
                         : "\(lock.biometryName) first, then your passcode. Both must pass.")
                }
            }

            Section {
                NavigationLink("Library Encryption") { LibraryEncryptionView() }
            } footer: {
                Text("Seal your library, downloads and 18+ titles with keys that only this app can use.")
            }

            if faceID || lock.hasPasscode {
                Section {
                    Picker("Lock After", selection: $delay) {
                        Text("Immediately").tag(0.0)
                        Text("1 minute").tag(60.0)
                        Text("5 minutes").tag(300.0)
                        Text("15 minutes").tag(900.0)
                    }
                } footer: {
                    Text("How long Hardback can stay in the background before it asks again. The app switcher always shows a blank screen.")
                }
            }
        }
        // "Both required" must not leave a copy of the 18+ key that Face ID alone can open.
        .onChange(of: mode) { Vault.shared.refreshBiometricItem() }
        .navigationTitle("App Lock")
        .navigationBarTitleDisplayMode(.inline)
        .sheet(item: $passcodeFlow) { flow in
            PasscodeSetupView(flow: flow)
        }
    }
}

/// Set, change or remove the passcode.
struct PasscodeSetupView: View {
    enum Flow: String, Identifiable {
        case set, change, remove
        case setRestricted, changeRestricted, removeRestricted
        var id: String { rawValue }
        var isRestricted: Bool { self == .setRestricted || self == .changeRestricted || self == .removeRestricted }
    }
    enum Step { case verify, new, confirm }

    let flow: Flow
    private let lock = AppLock.shared
    @Environment(\.dismiss) private var dismiss
    @State private var step: Step = .verify
    @State private var entry = ""
    @State private var first = ""
    @State private var length = 6
    @State private var message: String?

    private var activeLength: Int { step == .verify || flow.isRestricted ? lock.passcodeLength : length }

    private var title: String {
        switch step {
        case .verify:
            switch flow {
            case .remove: "Enter Your Passcode to Remove It"
            case .removeRestricted: "Enter Your Main Passcode to Remove the Restricted One"
            case .setRestricted, .changeRestricted: "Enter Your Main Passcode"
            default: "Enter Current Passcode"
            }
        case .new: flow.isRestricted ? "Choose a Restricted Passcode" : "Choose a Passcode"
        case .confirm: "Enter It Again"
        }
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 24) {
                Spacer(minLength: 0)
                Text(title).font(.title3.weight(.semibold)).multilineTextAlignment(.center)
                if step == .new, flow == .change, lock.hasRestrictedPasscode {
                    Text("Changing the length removes the restricted passcode.")
                        .font(.footnote).foregroundStyle(.secondary).multilineTextAlignment(.center)
                }
                if step == .new, !flow.isRestricted {
                    Picker("Length", selection: $length) {
                        Text("4 digits").tag(4)
                        Text("6 digits").tag(6)
                    }
                    .pickerStyle(.segmented)
                    .frame(width: 220)
                    .onChange(of: length) { entry = "" }
                }
                Text(message ?? " ").font(.subheadline).foregroundStyle(.red).frame(minHeight: 20)
                PasscodeKeypad(length: activeLength, entry: $entry, onComplete: handle)
                Spacer(minLength: 0)
            }
            .padding()
            .navigationTitle("Passcode")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } } }
        }
        .interactiveDismissDisabled()
        .onAppear { step = (flow == .set) ? .new : .verify }
    }

    private func handle(_ pin: String) {
        switch step {
        case .verify:
            if lock.checkPasscode(pin) {
                Vault.shared.keepAdultKey(pin: pin)
                switch flow {
                case .remove:
                    lock.removePasscode()
                    dismiss()
                case .removeRestricted:
                    lock.removeRestrictedPasscode()
                    dismiss()
                default:
                    advance(to: .new)
                }
            } else {
                fail("Wrong passcode.")
            }
        case .new:
            first = pin
            advance(to: .confirm)
        case .confirm:
            if pin == first {
                if flow.isRestricted {
                    if lock.setRestrictedPasscode(pin) {
                        dismiss()
                    } else {
                        message = "Choose one that is different from your main passcode."
                        step = .new
                        clear()
                    }
                } else if lock.setPasscode(pin) {
                    dismiss()
                } else {
                    fail("Couldn't save the passcode.")
                    step = .new
                }
            } else {
                message = "They didn't match. Start again."
                step = .new
                clear()
            }
        }
    }

    private func advance(to next: Step) {
        message = nil
        step = next
        clear()
    }

    private func fail(_ text: String) {
        message = text
        clear()
    }

    private func clear() {
        let typed = entry
        Task {
            try? await Task.sleep(for: .milliseconds(200))
            if entry == typed { entry = "" }
        }
    }
}
