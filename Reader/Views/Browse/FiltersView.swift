import SwiftUI

/// The filter sheet shown next to a source's search.
struct FiltersView: View {
    let filters: [SourceFilter]
    @Binding var selection: FilterSelection
    var onApply: () -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                ForEach(filters) { filter in
                    if case .group(let children) = filter.kind {
                        Section(filter.title ?? "") {
                            ForEach(children) { FilterRow(filter: $0, selection: $selection) }
                        }
                    } else {
                        FilterRow(filter: filter, selection: $selection)
                    }
                }
            }
            .navigationTitle("Filters")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Reset") { selection = FilterSelection() }.disabled(selection.isEmpty)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Apply") {
                        dismiss()
                        onApply()
                    }
                }
            }
        }
        .presentationDetents([.medium, .large])
    }
}

struct FilterRow: View {
    let filter: SourceFilter
    @Binding var selection: FilterSelection

    private func optionValue(_ index: Int, ids: [String]?, options: [String]) -> String {
        ids?[safe: index] ?? options[safe: index] ?? "\(index)"
    }

    var body: some View {
        switch filter.kind {
        case .text(let placeholder):
            TextField(filter.title ?? placeholder ?? "Text", text: Binding(
                get: { if case .text(let s)? = selection.values[filter.id] { s } else { "" } },
                set: { selection.set(filter.id, .text($0)) }))
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()

        case .sort(let canAscend, let options, let defaultIndex, let defaultAscending):
            let current: (Int, Bool) = {
                if case .sort(let i, let a)? = selection.values[filter.id] { return (i, a) }
                return (defaultIndex ?? 0, defaultAscending)
            }()
            Picker(filter.title ?? "Sort", selection: Binding(
                get: { current.0 },
                set: { selection.set(filter.id, .sort(index: $0, ascending: current.1)) })) {
                ForEach(Array(options.enumerated()), id: \.offset) { Text($1).tag($0) }
            }
            if canAscend {
                Toggle("Ascending", isOn: Binding(
                    get: { current.1 },
                    set: { selection.set(filter.id, .sort(index: current.0, ascending: $0)) }))
            }

        case .check(let name, let canExclude, let defaultValue):
            let state: Int? = {
                if case .check(let v)? = selection.values[filter.id] { return v }
                return defaultValue.map { $0 ? 1 : 0 }
            }()
            if canExclude {
                Button {
                    // none → included → excluded → none
                    let next: Int? = state == nil ? 1 : (state == 1 ? 0 : nil)
                    selection.set(filter.id, next.map { .check($0) })
                    if next == nil { selection.values[filter.id] = nil }
                } label: {
                    HStack {
                        Text(name ?? filter.title ?? "").foregroundStyle(.primary)
                        Spacer()
                        switch state {
                        case 1: Image(systemName: "checkmark.circle.fill").foregroundStyle(.tint)
                        case 0: Image(systemName: "xmark.circle.fill").foregroundStyle(.red)
                        default: Image(systemName: "circle").foregroundStyle(.secondary)
                        }
                    }
                }
            } else {
                Toggle(name ?? filter.title ?? "", isOn: Binding(
                    get: { state == 1 },
                    set: { on in
                        // Without an "exclude" state, off means no filter, unless the source has it on by default.
                        if !on, defaultValue != true {
                            selection.values[filter.id] = nil
                        } else {
                            selection.set(filter.id, .check(on ? 1 : 0))
                        }
                    }))
            }

        case .select(_, _, let options, let ids, let defaultValue):
            let values = options.indices.map { optionValue($0, ids: ids, options: options) }
            Picker(filter.title ?? "", selection: Binding(
                get: {
                    if case .select(let s)? = selection.values[filter.id] { return s }
                    return defaultValue ?? values.first ?? ""
                },
                set: { selection.set(filter.id, .select($0)) })) {
                ForEach(Array(options.enumerated()), id: \.offset) { Text($1).tag(values[$0]) }
            }

        case .multiSelect(_, let canExclude, _, let options, let ids, let defIn, let defEx):
            NavigationLink {
                MultiFilterList(filter: filter, canExclude: canExclude, options: options, ids: ids,
                                defaults: (defIn, defEx), selection: $selection)
            } label: {
                LabeledContent(filter.title ?? "") {
                    let n = count(defIn, defEx)
                    Text(n == 0 ? "Any" : "\(n) selected").foregroundStyle(.secondary)
                }
            }

        case .note(let text):
            Text(text).font(.footnote).foregroundStyle(.secondary)

        case .range(let lower, let upper, let decimal):
            let current: (Float?, Float?) = {
                if case .range(let f, let t)? = selection.values[filter.id] { return (f, t) }
                return (nil, nil)
            }()
            VStack(alignment: .leading) {
                if let title = filter.title { Text(title) }
                HStack {
                    RangeField(title: "From", value: current.0) { setRange(from: $0, to: current.1) }
                    Text("–")
                    RangeField(title: "To", value: current.1) { setRange(from: current.0, to: $0) }
                }
                .keyboardType(decimal ? .decimalPad : .numberPad)
                .textFieldStyle(.roundedBorder)
                if lower != nil || upper != nil {
                    Text("Between \(lower.map { "\($0)" } ?? "any") and \(upper.map { "\($0)" } ?? "any")")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }

        case .group(let children):
            ForEach(children) { FilterRow(filter: $0, selection: $selection) }
        }
    }

    private func count(_ defIn: [String], _ defEx: [String]) -> Int {
        if case .multi(let i, let e)? = selection.values[filter.id] { return i.count + e.count }
        return defIn.count + defEx.count
    }

    private func setRange(from: Float?, to: Float?) {
        if from == nil, to == nil {
            selection.values[filter.id] = nil
        } else {
            selection.set(filter.id, .range(from: from, to: to))
        }
    }
}

/// A number field that keeps the text as typed; turning it into a number and back on every key made "1" into "1.0".
private struct RangeField: View {
    let title: String
    let value: Float?
    let update: (Float?) -> Void
    @State private var text = ""

    /// Decimal pads type the region's own separator.
    private static func number(_ text: String) -> Float? { Float(text.replacingOccurrences(of: ",", with: ".")) }

    private static func label(_ value: Float?) -> String {
        guard let value else { return "" }
        return value == value.rounded() && abs(value) < 1e9 ? String(Int(value)) : "\(value)"
    }

    var body: some View {
        TextField(title, text: $text)
            .onAppear { text = Self.label(value) }
            .onChange(of: text) { _, new in
                let number = Self.number(new)
                if number != value { update(number) }
            }
            .onChange(of: value) { _, new in
                // Changed from outside, for example by Reset.
                if new != Self.number(text) { text = Self.label(new) }
            }
    }
}

private struct MultiFilterList: View {
    let filter: SourceFilter
    let canExclude: Bool
    let options: [String]
    let ids: [String]?
    let defaults: ([String], [String])
    @Binding var selection: FilterSelection

    private var current: (included: [String], excluded: [String]) {
        if case .multi(let i, let e)? = selection.values[filter.id] { return (i, e) }
        return defaults
    }

    var body: some View {
        List {
            ForEach(Array(options.enumerated()), id: \.offset) { index, name in
                let value = ids?[safe: index] ?? name
                Button {
                    var (included, excluded) = current
                    if included.contains(value) {
                        included.removeAll { $0 == value }
                        if canExclude { excluded.append(value) }
                    } else if excluded.contains(value) {
                        excluded.removeAll { $0 == value }
                    } else {
                        included.append(value)
                    }
                    // Nothing chosen is a choice too when the filter starts with something chosen.
                    let untouched = included.isEmpty && excluded.isEmpty && defaults.0.isEmpty && defaults.1.isEmpty
                    selection.values[filter.id] = untouched ? nil : .multi(included: included, excluded: excluded)
                } label: {
                    HStack {
                        Text(name).foregroundStyle(.primary)
                        Spacer()
                        if current.included.contains(value) {
                            Image(systemName: "checkmark").foregroundStyle(.tint)
                        } else if current.excluded.contains(value) {
                            Image(systemName: "xmark").foregroundStyle(.red)
                        }
                    }
                }
            }
        }
        .navigationTitle(filter.title ?? "Filter")
        .navigationBarTitleDisplayMode(.inline)
    }
}
