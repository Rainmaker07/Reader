import Observation
import SwiftUI

/// Observable wrapper so setting rows refresh when a value is written.
@MainActor
@Observable
final class SettingsModel {
    let store: any SettingsStore
    private(set) var revision = 0

    init(store: any SettingsStore) { self.store = store }

    func changed(_ item: SettingItem) {
        revision += 1
        if let name = item.notification, !name.isEmpty { store.notify(name) }
    }

    func reset() {
        store.reset()
        revision += 1
    }

    /// Whether a row's `requires` / `requiresFalse` conditions let it show.
    func isVisible(_ item: SettingItem) -> Bool {
        _ = revision
        if let key = item.requires, !(store.bool(key) ?? false) { return false }
        if let key = item.requiresFalse, store.bool(key) ?? false { return false }
        return true
    }
}

/// A source's own screen: its preferences, plus the website and cookie tools every source gets.
struct SourceSettingsView: View {
    let source: any MangaSource
    @Environment(SourceManager.self) private var manager
    @Environment(\.dismiss) private var dismiss
    @State private var model: SettingsModel?
    @State private var cookiesCleared = false
    @State private var confirmReset = false
    @State private var confirmUninstall = false
    /// A Paperback extension's own settings, when it has any.
    @State private var paperbackForm: PaperbackForm?
    private let watch = TelemetryWatch.shared

    private var installed: InstalledExtension? {
        manager.installed.first { $0.info.id == source.info.id && $0.info.kind == source.info.kind }
    }

    var body: some View {
        Form {
            Section {
                HStack(spacing: 14) {
                    SourceIcon(info: source.info, size: 48)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(source.info.name).font(.headline)
                        HStack(spacing: 6) {
                            KindBadge(kind: source.info.kind)
                            Text("v\(source.info.version)").font(.caption).foregroundStyle(.secondary)
                            if let language = source.info.language {
                                Text(language.uppercased()).font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                }
                if let summary = source.info.summary, !summary.isEmpty {
                    Text(summary).font(.callout).foregroundStyle(.secondary)
                }
            }

            if let settings = source.settings, let model {
                SettingSections(items: settings.items, model: model)
            }

            if let paperback = source as? PaperbackSource, let paperbackForm {
                Section {
                    NavigationLink {
                        PaperbackFormView(source: paperback, title: "Extension Settings", form: paperbackForm)
                    } label: {
                        Label("Extension Settings", systemImage: "slider.horizontal.3")
                    }
                } footer: {
                    Text("Options this extension provides itself.")
                }
            }

            if let website = SiteMemory.website(for: source.info) {
                Section {
                    Button("Open Website", systemImage: "safari") { CloudflareSolver.shared.open(website) }
                    Button("Clear Cookies for This Site", systemImage: "trash") {
                        Task {
                            await Cloudflare.clearCookies(for: website)
                            cookiesCleared = true
                        }
                    }
                } header: {
                    Text("Website")
                } footer: {
                    Text(cookiesCleared ? "Cookies cleared. The site may ask you to pass its check or log in again."
                                        : "Open the site to log in or pass a Cloudflare check by hand.")
                }
            }

            privacySection

            Section {
                NavigationLink {
                    RequestLogView(sourceId: source.info.id, name: source.info.name)
                } label: {
                    Label("Request Log", systemImage: "list.bullet.rectangle")
                }
            } footer: {
                Text("The latest requests this source made. Useful when it fails; kept only until you close the app.")
            }

            Section {
                if model != nil {
                    Button("Reset Source Settings", systemImage: "arrow.counterclockwise", role: .destructive) { confirmReset = true }
                }
                if let installed {
                    Button("Uninstall", systemImage: "trash", role: .destructive) { confirmUninstall = true }
                        .confirmationDialog("Uninstall \(installed.info.name)?", isPresented: $confirmUninstall, titleVisibility: .visible) {
                            Button("Uninstall", role: .destructive) {
                                manager.uninstall(installed)
                                dismiss()
                            }
                        }
                }
            }
        }
        .navigationTitle(source.info.name)
        .navigationBarTitleDisplayMode(.inline)
        .confirmationDialog("Reset this source's settings to their defaults?", isPresented: $confirmReset, titleVisibility: .visible) {
            Button("Reset", role: .destructive) { model?.reset() }
        }
        .task {
            if model == nil, let settings = source.settings { model = SettingsModel(store: settings.store) }
            if let paperback = source as? PaperbackSource {
                let loaded = try? await paperback.settingsForm(ref: nil, fresh: true)
                paperbackForm = (loaded?.isEmpty ?? true) ? nil : loaded
            }
        }
    }
}

extension SourceSettingsView {
    /// Whether the extension sends data to servers other than its own site.
    @ViewBuilder
    var privacySection: some View {
        let findings = watch.findings(for: source.info.id)
        Section {
            if findings.isEmpty {
                Label("Nothing seen", systemImage: "checkmark.shield").foregroundStyle(.secondary)
            } else {
                ForEach(findings) { finding in
                    VStack(alignment: .leading, spacing: 3) {
                        Text(finding.host).font(.body.monospaced()).textSelection(.enabled)
                        Text(finding.kind.summary + (finding.example.map { " · \($0)" } ?? ""))
                            .font(.caption)
                            .foregroundStyle(finding.kind == .inCode ? Color.secondary : Color.orange)
                    }
                }
                Button("Clear", systemImage: "xmark.circle") { watch.clear(source.info.id) }
            }
        } header: {
            Text("Privacy")
        } footer: {
            Text("Hardback looks at where an extension sends requests while you use it, and at web addresses in its code, and flags analytics or telemetry and data sent to other sites. It can only flag what it recognises, so \"nothing seen\" is not a guarantee. What an extension sends is up to its author.")
        }
    }
}

// MARK: - Rows

private struct SettingSection: Identifiable {
    let id: String
    var title: String?
    var footer: String?
    var items: [SettingItem]
}

/// Lays out items as form sections: groups become sections, loose items share one.
struct SettingSections: View {
    let items: [SettingItem]
    let model: SettingsModel

    private var sections: [SettingSection] {
        var result: [SettingSection] = []
        var loose: [SettingItem] = []
        func flush() {
            if !loose.isEmpty { result.append(SettingSection(id: "loose-\(result.count)", items: loose)) }
            loose = []
        }
        for item in items {
            if case .group(let footer, let children) = item.kind {
                flush()
                result.append(SettingSection(id: item.id, title: item.title.isEmpty ? nil : item.title, footer: footer, items: children))
            } else {
                loose.append(item)
            }
        }
        flush()
        return result
    }

    var body: some View {
        ForEach(sections) { section in
            Section {
                ForEach(section.items) { item in
                    SettingRow(item: item, model: model)
                }
            } header: {
                if let title = section.title { Text(title) }
            } footer: {
                if let footer = section.footer { Text(footer) }
            }
        }
    }
}

struct SettingRow: View {
    let item: SettingItem
    let model: SettingsModel
    @State private var confirming = false

    var body: some View {
        if model.isVisible(item) {
            content
        }
    }

    @ViewBuilder
    private var content: some View {
        switch item.kind {
        case .group(_, let children):
            ForEach(children) { SettingRow(item: $0, model: model) }

        case .page(let children):
            NavigationLink(item.title) {
                Form { SettingSections(items: children, model: model) }
                    .navigationTitle(item.title)
                    .navigationBarTitleDisplayMode(.inline)
            }

        case .toggle(let defaultValue):
            Toggle(isOn: Binding(
                get: { _ = model.revision; return item.key.flatMap { model.store.bool($0) } ?? defaultValue },
                set: { write(.bool($0)) })) {
                titleView
            }

        case .select(let values, let titles, let defaultValue):
            Picker(selection: Binding(
                get: {
                    _ = model.revision
                    return item.key.flatMap { model.store.string($0) } ?? defaultValue ?? values.first ?? ""
                },
                set: { write(.string($0)) })) {
                ForEach(Array(values.enumerated()), id: \.offset) { index, value in
                    Text(titles?[safe: index] ?? value).tag(value)
                }
            } label: {
                titleView
            }

        case .multiSelect(let values, let titles, let defaults):
            NavigationLink {
                MultiSelectList(item: item, values: values, titles: titles, defaults: defaults, model: model)
            } label: {
                LabeledContent {
                    Text(summary(values: values, titles: titles, defaults: defaults))
                        .lineLimit(1)
                } label: {
                    titleView
                }
            }

        case .stepper(let min, let max, let step, let defaultValue):
            let integral = [min, max, step].allSatisfy { $0 == $0.rounded() }
            let value = Binding<Double>(
                get: { _ = model.revision; return item.key.flatMap { model.store.number($0) } ?? defaultValue ?? min },
                set: { write(integral ? .int(Int($0.rounded())) : .double($0)) })
            Stepper(value: value, in: min...Swift.max(min, max), step: step > 0 ? step : 1) {
                LabeledContent {
                    Text(value.wrappedValue.formatted())
                } label: {
                    titleView
                }
            }

        case .segment(let options, let defaultIndex):
            VStack(alignment: .leading) {
                titleView
                Picker(item.title, selection: Binding(
                    get: { _ = model.revision; return Int(item.key.flatMap { model.store.number($0) } ?? Double(defaultIndex)) },
                    set: { write(.int($0)) })) {
                    ForEach(Array(options.enumerated()), id: \.offset) { index, option in
                        Text(option).tag(index)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
            }

        case .text(let placeholder, let secure, let defaultValue):
            let text = Binding<String>(
                get: { _ = model.revision; return item.key.flatMap { model.store.string($0) } ?? defaultValue ?? "" },
                set: { write(.string($0)) })
            LabeledContent {
                if secure {
                    SecureField(placeholder ?? "", text: text).multilineTextAlignment(.trailing)
                } else {
                    TextField(placeholder ?? "", text: text)
                        .multilineTextAlignment(.trailing)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                }
            } label: {
                titleView
            }

        case .link(let url):
            Link(destination: url) {
                Label(item.title, systemImage: "arrow.up.right.square")
            }

        case .button(let confirmTitle, let destructive):
            Button(item.title, role: destructive ? .destructive : nil) {
                if confirmTitle != nil { confirming = true } else { model.store.notify(item.notification ?? "") }
            }
            .confirmationDialog(confirmTitle ?? item.title, isPresented: $confirming, titleVisibility: .visible) {
                Button(item.title, role: destructive ? .destructive : nil) { model.store.notify(item.notification ?? "") }
            }

        case .editableList(let placeholder, let defaults):
            NavigationLink {
                EditableListView(item: item, placeholder: placeholder, defaults: defaults, model: model)
            } label: {
                titleView
            }
        }
    }

    private var titleView: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(item.title)
            if let subtitle = item.subtitle, !subtitle.isEmpty {
                Text(subtitle).font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private func write(_ value: SettingValue) {
        guard let key = item.key else { return }
        model.store.set(key, value)
        model.changed(item)
    }

    private func summary(values: [String], titles: [String]?, defaults: [String]) -> String {
        _ = model.revision
        let selected = item.key.flatMap { model.store.strings($0) } ?? defaults
        let names = selected.map { value in values.firstIndex(of: value).flatMap { titles?[safe: $0] } ?? value }
        return names.isEmpty ? "None" : names.joined(separator: ", ")
    }
}

private struct MultiSelectList: View {
    let item: SettingItem
    let values: [String]
    let titles: [String]?
    let defaults: [String]
    let model: SettingsModel

    private var selected: [String] {
        _ = model.revision
        return item.key.flatMap { model.store.strings($0) } ?? defaults
    }

    var body: some View {
        List {
            ForEach(Array(values.enumerated()), id: \.offset) { index, value in
                Button {
                    var current = selected
                    if let at = current.firstIndex(of: value) { current.remove(at: at) } else { current.append(value) }
                    if let key = item.key {
                        model.store.set(key, .strings(current))
                        model.changed(item)
                    }
                } label: {
                    HStack {
                        Text(titles?[safe: index] ?? value).foregroundStyle(.primary)
                        Spacer()
                        if selected.contains(value) { Image(systemName: "checkmark").foregroundStyle(.tint) }
                    }
                }
            }
        }
        .navigationTitle(item.title)
        .navigationBarTitleDisplayMode(.inline)
    }
}

private struct EditableListView: View {
    let item: SettingItem
    let placeholder: String?
    let defaults: [String]
    let model: SettingsModel
    @State private var newValue = ""

    private var values: [String] {
        _ = model.revision
        return item.key.flatMap { model.store.strings($0) } ?? defaults
    }

    var body: some View {
        List {
            ForEach(values, id: \.self) { Text($0) }
                .onDelete { offsets in
                    var current = values
                    current.remove(atOffsets: offsets)
                    save(current)
                }
            HStack {
                TextField(placeholder ?? "Add", text: $newValue)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .onSubmit(add)
                Button("Add", action: add).disabled(newValue.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
        .navigationTitle(item.title)
        .navigationBarTitleDisplayMode(.inline)
    }

    private func add() {
        let value = newValue.trimmingCharacters(in: .whitespaces)
        guard !value.isEmpty else { return }
        if !values.contains(value) { save(values + [value]) }
        newValue = ""
    }

    private func save(_ list: [String]) {
        guard let key = item.key else { return }
        model.store.set(key, .strings(list))
        model.changed(item)
    }
}

extension Array {
    subscript(safe index: Int) -> Element? { indices.contains(index) ? self[index] : nil }
}

/// The latest requests a source made and what came back, to see why one fails.
struct RequestLogView: View {
    let sourceId: String
    let name: String
    @State private var entries: [RequestLog.Entry] = []

    var body: some View {
        List {
            if entries.isEmpty {
                ContentUnavailableView("No Requests Yet", systemImage: "list.bullet.rectangle",
                                       description: Text("Use the source, then come back here."))
            }
            ForEach(entries) { entry in
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text(entry.method).font(.caption.weight(.bold)).padding(.horizontal, 6).padding(.vertical, 2)
                            .background(.fill.tertiary, in: .capsule)
                        if let status = entry.status {
                            Text("\(status)").font(.caption.weight(.semibold))
                                .foregroundStyle((200..<300).contains(status) ? Color.green : Color.red)
                        } else {
                            Text("Failed").font(.caption.weight(.semibold)).foregroundStyle(.red)
                        }
                        Spacer()
                        Text(entry.date, style: .time).font(.caption).foregroundStyle(.secondary)
                    }
                    Text(entry.url).font(.footnote).lineLimit(3)
                    if let body = entry.requestBody { detail("Sent", body) }
                    if let error = entry.error { detail("Error", error) }
                    if let response = entry.response { detail("Got", response) }
                }
                .padding(.vertical, 2)
                .contentShape(Rectangle())
                .contextMenu {
                    Button("Copy Request", systemImage: "doc.on.doc") { UIPasteboard.general.string = entry.text }
                    Button("Copy URL", systemImage: "link") { UIPasteboard.general.string = entry.url }
                }
                .swipeActions(edge: .trailing) {
                    Button("Copy", systemImage: "doc.on.doc") { UIPasteboard.general.string = entry.text }
                        .tint(.indigo)
                }
            }
        }
        .navigationTitle("Request Log")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Menu("More", systemImage: "ellipsis") {
                    Button("Refresh", systemImage: "arrow.clockwise") { reload() }
                    Button("Copy All", systemImage: "doc.on.doc") { UIPasteboard.general.string = RequestLog.shared.text(for: sourceId) }
                        .disabled(entries.isEmpty)
                    Button("Clear", systemImage: "trash", role: .destructive) {
                        RequestLog.shared.clear(sourceId)
                        reload()
                    }
                }
            }
        }
        .onAppear(perform: reload)
    }

    private func detail(_ label: String, _ text: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label).font(.caption2.weight(.semibold)).foregroundStyle(.secondary)
            Text(text).font(.system(.caption, design: .monospaced)).lineLimit(6)
        }
    }

    private func reload() { entries = RequestLog.shared.entries(for: sourceId) }
}
