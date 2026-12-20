import SwiftUI

/// Privacy and legal notes, shown in Settings and once on first launch.
struct LegalView: View {
    var body: some View {
        List {
            Section("Privacy") {
                note("No account, no analytics", "Hardback has no server of its own. It doesn't collect, sell or send usage data to its developer.")
                note("Your data stays on your device", "Your library, reading progress, shelves and downloads are stored on this iPhone. A backup file only goes where you save it.")
                note("Sources see your requests", "When you browse or read, Hardback connects directly to the sites behind your sources. They can see your IP address and what you open, as in any browser. Their own privacy policies apply.")
                note("Cookies", "Cookies from passing a site's check or logging in are kept in the app and can be cleared in Settings.")
                note("Notifications", "New-chapter notifications are created on the device. Nothing is sent to a push service.")
                note("Extensions can phone home", "Hardback itself sends no telemetry, but an extension is someone else's code and may. Hardback flags extensions that send data to servers other than their own site, or that contain analytics addresses. See each source's Privacy section in its settings. It can only flag what it recognises.")
                note("Restricted passcode", "An optional second passcode opens Hardback with 18+ content hidden. It hides content in the app. Library encryption (App Lock) also seals your 18+ titles with a key it can never open.")
            }
            Section("Content & Copyright") {
                note("No content is included", "Hardback ships without any sources and hosts no manga. Everything you read comes from files you add or repositories you choose.")
                note("Your responsibility", "Only use sources and files you have the right to read, for example manga you own in print or works offered freely by their creators. You are responsible for following the laws of your country and the terms of the sites you visit.")
                note("Third-party extensions", "Paperback and Aidoku extensions are written by other people and run code on your device inside a sandbox. Hardback is not affiliated with those projects or their repositories, and can't vouch for what they do.")
            }
            Section("Open Source") {
                note("Components", "WasmKit (Apache 2.0) runs WebAssembly extensions. SwiftSoup (MIT) parses HTML. Cheerio (MIT) powers Paperback-style HTML parsing.")
                note("Trademarks", "Paperback, Aidoku and other names belong to their owners and appear only to describe compatibility.")
            }
            Section {
                Text("Provided as is, without warranty.").font(.footnote).foregroundStyle(.secondary)
            }
        }
        .navigationTitle("Privacy & Legal")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func note(_ title: String, _ text: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.body.weight(.semibold))
            Text(text).font(.callout).foregroundStyle(.secondary)
        }
        .padding(.vertical, 2)
    }
}

/// A short first-launch notice.
struct WelcomeNotice: View {
    var accept: () -> Void
    @State private var showDetails = false

    var body: some View {
        NavigationStack {
            VStack(spacing: 22) {
                Image(systemName: "books.vertical.fill").font(.system(size: 56)).foregroundStyle(.tint)
                Text("Welcome to Hardback").font(.largeTitle.bold())
                VStack(alignment: .leading, spacing: 14) {
                    row("hand.raised.fill", "Private by design", "No account and no tracking. Your library stays on this device.")
                    row("tray.fill", "Bring your own content", "Hardback includes no manga or sources. Add files you own or repositories you trust.")
                    row("checkmark.shield.fill", "Read lawfully", "Only use sources you have the right to read. You are responsible for what you add.")
                }
                Spacer()
                Button("Privacy & Legal Details") { showDetails = true }
                Button(action: accept) {
                    Text("Continue").font(.headline).frame(maxWidth: .infinity).padding(.vertical, 6)
                }
                .buttonStyle(.glassProminent)
            }
            .padding(24)
            .navigationDestination(isPresented: $showDetails) { LegalView() }
        }
        .interactiveDismissDisabled()
    }

    private func row(_ symbol: String, _ title: String, _ text: String) -> some View {
        HStack(alignment: .top, spacing: 14) {
            Image(systemName: symbol).font(.title2).foregroundStyle(.tint).frame(width: 34)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.headline)
                Text(text).font(.subheadline).foregroundStyle(.secondary)
            }
        }
    }
}
