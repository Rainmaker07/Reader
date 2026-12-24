import SwiftUI

/// A Paperback extension's own settings screen. The extension describes it (toggles, pickers, text fields,
/// buttons, nested pages) and keeps the values itself; this view draws it and passes each change back.
struct PaperbackFormView: View {
    let source: PaperbackSource
    let title: String
    @State private var form: PaperbackForm
    @State private var failure: String?
    /// A nested page starts empty and fills in once the extension has built it.
    @State private var loaded: Bool
    @FocusState private var focused: String?
    /// The text field with typing the extension hasn't been told about yet.
    @State private var edited: String?
    @Environment(\.dismiss) private var dismiss

    init(source: PaperbackSource, title: String, form: PaperbackForm, needsLoad: Bool = false) {
        self.source = source
        self.title = title
        _form = State(initialValue: form)
        _loaded = State(initialValue: !needsLoad)
    }

    var body: some View {
        Form {
            ForEach(form.sections.indices, id: \.self) { s in
                Section {
                    ForEach(form.sections[s].rows.indices, id: \.self) { r in
                        rowView(s, r)
                    }
                } header: {
                    if let header = form.sections[s].header { Text(header) }
                } footer: {
                    if let footer = form.sections[s].footer { Text(footer) }
                }
            }
            if let failure {
                Section { Text(failure).foregroundStyle(.red) }
            }
        }
        .overlay {
            if !loaded { ProgressView() }
        }
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if let submit = form.submitRef {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        Task {
                            await commitEdited()
                            await run(submit, nil)
                            dismiss()
                        }
                    }
                }
            }
        }
        .onChange(of: focused) { old, new in
            if let old, old != new { commitText(id: old) }
        }
        .task { await reload() }
        // Leaving with the back button doesn't end the editing first.
        .onDisappear { Task { await commitEdited() } }
    }

    // MARK: Rows

    @ViewBuilder
    private func rowView(_ s: Int, _ r: Int) -> some View {
        if let row = row(s, r) {
            switch row.kind {
            case "toggle":
                Toggle(isOn: binding(s, r, \.flag, false)) { label(row) }
            case "text":
                VStack(alignment: .leading, spacing: 4) {
                    label(row)
                    if row.secure == true {
                        SecureField("Value", text: binding(s, r, \.text, "", commit: false))
                            .focused($focused, equals: row.id)
                            .onSubmit { commitText(id: row.id) }
                    } else {
                        TextField("Value", text: binding(s, r, \.text, "", commit: false))
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .focused($focused, equals: row.id)
                            .submitLabel(.done)
                            .onSubmit { commitText(id: row.id) }
                    }
                }
            case "select":
                selectView(s, r, row)
            case "stepper":
                let low = row.min ?? 0
                let high = Swift.max(row.max ?? 1_000_000, low)
                Stepper(value: binding(s, r, \.number, 0), in: low...high, step: row.step.flatMap { $0 > 0 ? $0 : nil } ?? 1) {
                    HStack {
                        label(row)
                        Spacer()
                        Text((row.number ?? 0).formatted()).foregroundStyle(.secondary)
                    }
                }
            case "button":
                Button { send(row.ref, nil) } label: { label(row) }
            case "nav":
                if let nested = row.formRef {
                    NavigationLink {
                        PaperbackFormView(source: source, title: row.title,
                                          form: PaperbackForm(ref: nested, sections: []), needsLoad: true)
                    } label: {
                        HStack {
                            label(row)
                            if let text = row.text { Spacer(); Text(text).foregroundStyle(.secondary) }
                        }
                    }
                } else {
                    label(row)
                }
            case "link":
                if let url = row.url.flatMap(URL.init(string:)) {
                    Link(destination: url) { label(row) }
                } else {
                    label(row)
                }
            default:
                if row.ref != nil {
                    Button { send(row.ref, nil) } label: { labelWithValue(row) }
                } else {
                    labelWithValue(row)
                }
            }
        }
    }

    @ViewBuilder
    private func selectView(_ s: Int, _ r: Int, _ row: PaperbackFormRow) -> some View {
        let options = row.options ?? []
        if row.multi == true {
            NavigationLink {
                PaperbackMultiSelect(title: row.title, options: options, selected: binding(s, r, \.selected, []))
            } label: {
                HStack {
                    label(row)
                    Spacer()
                    Text(summary(row)).foregroundStyle(.secondary).lineLimit(1)
                }
            }
        } else {
            let single = Binding<String>(
                get: { self.row(s, r)?.selected?.first ?? "" },
                set: { value in
                    guard self.row(s, r) != nil else { return }
                    form.sections[s].rows[r].selected = [value]
                    send(row.ref, [value])
                })
            Picker(selection: single) {
                if (row.selected ?? []).isEmpty { Text("None").tag("") }
                ForEach(options, id: \.id) { Text($0.title).tag($0.id) }
            } label: { label(row) }
            .pickerStyle(.menu)
        }
    }

    private func summary(_ row: PaperbackFormRow) -> String {
        let chosen = (row.selected ?? []).compactMap { id in row.options?.first { $0.id == id }?.title }
        return chosen.isEmpty ? "None" : chosen.joined(separator: ", ")
    }

    private func label(_ row: PaperbackFormRow) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            if !row.title.isEmpty { Text(row.title) }
            if let subtitle = row.subtitle {
                Text(subtitle).font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private func labelWithValue(_ row: PaperbackFormRow) -> some View {
        HStack {
            label(row)
            if let text = row.text { Spacer(); Text(text).foregroundStyle(.secondary) }
        }
    }

    // MARK: State

    private func row(_ s: Int, _ r: Int) -> PaperbackFormRow? {
        guard form.sections.indices.contains(s), form.sections[s].rows.indices.contains(r) else { return nil }
        return form.sections[s].rows[r]
    }

    /// Edits the local copy at once and tells the extension (unless `commit` is false, e.g. while typing).
    private func binding<T>(_ s: Int, _ r: Int, _ path: WritableKeyPath<PaperbackFormRow, T?>, _ fallback: T,
                            commit: Bool = true) -> Binding<T> {
        Binding(
            get: { row(s, r)?[keyPath: path] ?? fallback },
            set: { value in
                guard row(s, r) != nil else { return }
                form.sections[s].rows[r][keyPath: path] = value
                if commit { send(form.sections[s].rows[r].ref, value) } else { edited = form.sections[s].rows[r].id }
            })
    }

    private func textRow(id: String) -> PaperbackFormRow? {
        form.sections.lazy.flatMap(\.rows).first { $0.id == id && $0.kind == "text" }
    }

    private func commitText(id: String) {
        guard let row = textRow(id: id) else { return }
        if edited == id { edited = nil }
        send(row.ref, row.text ?? "")
    }

    private func commitEdited() async {
        guard let id = edited, let row = textRow(id: id), let ref = row.ref else { return }
        edited = nil
        await run(ref, row.text ?? "")
    }

    private func send(_ ref: String?, _ value: Any?) {
        guard let ref else { return }
        Task {
            await run(ref, value)
            await reload()
        }
    }

    private func run(_ ref: String, _ value: Any?) async {
        do {
            try await source.settingsAct(ref, value)
            failure = nil
        } catch {
            failure = error.localizedDescription
        }
    }

    private func reload() async {
        do {
            var fresh = try await source.settingsForm(ref: form.ref, fresh: false)
            // Typing that goes on while the form reloads stays.
            if let id = edited, let typed = textRow(id: id)?.text {
                for s in fresh.sections.indices {
                    for r in fresh.sections[s].rows.indices where fresh.sections[s].rows[r].id == id {
                        fresh.sections[s].rows[r].text = typed
                    }
                }
            }
            form = fresh
        } catch {
            failure = error.localizedDescription
        }
        loaded = true
    }
}

private struct PaperbackMultiSelect: View {
    let title: String
    let options: [PaperbackFormOption]
    @Binding var selected: [String]

    var body: some View {
        List(options, id: \.id) { option in
            Button {
                if let index = selected.firstIndex(of: option.id) { selected.remove(at: index) } else { selected.append(option.id) }
            } label: {
                HStack {
                    Text(option.title)
                    Spacer()
                    if selected.contains(option.id) { Image(systemName: "checkmark").foregroundStyle(.tint) }
                }
            }
            .foregroundStyle(.primary)
        }
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
    }
}
