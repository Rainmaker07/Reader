import SwiftUI

/// The number pad and dots shared by the lock screen and passcode setup.
struct PasscodeKeypad: View {
    let length: Int
    @Binding var entry: String
    var disabled = false
    var onComplete: (String) -> Void

    private let rows = [["1", "2", "3"], ["4", "5", "6"], ["7", "8", "9"]]

    var body: some View {
        VStack(spacing: 28) {
            HStack(spacing: 16) {
                ForEach(0..<length, id: \.self) { index in
                    Circle()
                        .fill(index < entry.count ? Color.primary : Color.secondary.opacity(0.25))
                        .frame(width: 14, height: 14)
                }
            }
            VStack(spacing: 14) {
                ForEach(rows, id: \.self) { row in
                    HStack(spacing: 22) { ForEach(row, id: \.self) { key($0) } }
                }
                HStack(spacing: 22) {
                    Color.clear.frame(width: 76, height: 76)
                    key("0")
                    Button {
                        if !entry.isEmpty { entry.removeLast() }
                    } label: {
                        Image(systemName: "delete.left").font(.title2).frame(width: 76, height: 76)
                            .contentShape(.circle)
                    }
                    .buttonStyle(.plain)
                    .opacity(entry.isEmpty ? 0.3 : 1)
                }
            }
            .disabled(disabled)
            .opacity(disabled ? 0.4 : 1)
        }
    }

    private func key(_ digit: String) -> some View {
        Button {
            // A full row is only still showing because its clearing is a moment away: a tap now starts the next try.
            if entry.count >= length { entry = "" }
            entry.append(digit)
            if entry.count == length { onComplete(entry) }
        } label: {
            Text(digit)
                .font(.system(size: 30, weight: .regular, design: .rounded))
                .frame(width: 76, height: 76)
                .glassEffect(.regular.interactive(), in: .circle)
                // Without this only the digit itself takes the tap, though the whole circle reacts to the finger.
                .contentShape(.circle)
        }
        .buttonStyle(.plain)
    }
}

/// Full-screen lock shown in its own window above everything, including the reader.
struct LockView: View {
    let lock: AppLock
    @State private var entry = ""
    @State private var shake = 0
    @State private var lockedOut = false

    var body: some View {
        ZStack {
            Color(.systemBackground).ignoresSafeArea()
            if lock.state == .locked {
                content
            } else {
                Image(systemName: "lock.fill").font(.system(size: 44)).foregroundStyle(.secondary)
            }
        }
        .task(id: "\(lock.state)-\(lock.stage)") {
            if lock.state == .locked, lock.stage == .biometric {
                try? await Task.sleep(for: .milliseconds(350))
                await lock.attemptBiometric()
            }
        }
    }

    private var content: some View {
        VStack(spacing: 22) {
            Spacer()
            Image(systemName: "lock.fill").font(.system(size: 44)).foregroundStyle(.tint)
            Text(lock.stage == .passcode && lock.needsBoth ? "Enter Passcode" : "Hardback Is Locked")
                .font(.title2.weight(.semibold))

            TimelineView(.periodic(from: .now, by: 1)) { _ in
                let wait = Int(lock.lockoutRemaining.rounded(.up))
                Text(wait > 0 ? "Try again in \(wait) s." : (lock.message ?? " "))
                    .font(.subheadline)
                    .foregroundStyle(wait > 0 || lock.message?.hasPrefix("Wrong") == true ? Color.red : Color.secondary)
                    .multilineTextAlignment(.center)
                    .frame(minHeight: 20)
            }

            if lock.showsKeypad {
                PasscodeKeypad(length: lock.passcodeLength, entry: $entry, disabled: lockedOut) { pin in
                    if !lock.submit(pin) {
                        withAnimation(.default) { shake += 1 }
                        Task {
                            try? await Task.sleep(for: .milliseconds(250))
                            // Unless the next try has already been started.
                            if entry == pin { entry = "" }
                        }
                    }
                }
                .modifier(Shake(amount: 10, shakes: CGFloat(shake)))
                // Runs when the keypad appears and after every wrong code, and gives the keypad back when the wait is over.
                .task(id: shake) {
                    while lock.lockoutRemaining > 0, !Task.isCancelled {
                        lockedOut = true
                        try? await Task.sleep(for: .seconds(lock.lockoutRemaining + 0.05))
                    }
                    if !Task.isCancelled { lockedOut = false }
                }
            }

            if lock.showsBiometricButton {
                Button {
                    Task { await lock.attemptBiometric() }
                } label: {
                    Label("Unlock with \(lock.biometryName)", systemImage: "faceid").padding(.horizontal, 8)
                }
                .buttonStyle(.glass)
                .controlSize(.large)
            }
            Spacer()
        }
        .padding()
    }
}

private struct Shake: GeometryEffect {
    var amount: CGFloat
    var shakes: CGFloat
    var animatableData: CGFloat {
        get { shakes }
        set { shakes = newValue }
    }
    nonisolated func effectValue(size: CGSize) -> ProjectionTransform {
        ProjectionTransform(CGAffineTransform(translationX: amount * sin(shakes * .pi * 2), y: 0))
    }
}
