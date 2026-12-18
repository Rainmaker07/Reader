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
                Text(lock.isConfigured ? "Reader locks when you leave it." : "Turn on one or both to lock the app.")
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

            if faceID || lock.hasPasscode {
                Section {
                    Picker("Lock After", selection: $delay) {
                        Text("Immediately").tag(0.0)
                        Text("1 minute").tag(60.0)
                        Text("5 minutes").tag(300.0)
                        Text("15 minutes").tag(900.0)
                    }
                } footer: {
                    Text("How long Reader can stay in the background before it asks again. The app switcher always shows a blank screen.")
                }
            }
        }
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
        var id: String { rawValue }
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

    private var activeLength: Int { step == .verify ? lock.passcodeLength : length }

    private var title: String {
        switch step {
        case .verify: flow == .remove ? "Enter Your Passcode to Remove It" : "Enter Current Passcode"
        case .new: "Choose a Passcode"
        case .confirm: "Enter It Again"
        }
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 24) {
                Spacer(minLength: 0)
                Text(title).font(.title3.weight(.semibold)).multilineTextAlignment(.center)
                if step == .new {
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
                if flow == .remove {
                    lock.removePasscode()
                    dismiss()
                } else {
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
                if lock.setPasscode(pin) { dismiss() } else { fail("Couldn't save the passcode."); step = .new }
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
        Task {
            try? await Task.sleep(for: .milliseconds(200))
            entry = ""
        }
    }
}
