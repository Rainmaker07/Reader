import SwiftData
import SwiftUI

/// The colours a tag can have.
enum TagColor {
    static let all: [(name: String, color: Color)] = [
        ("red", .red), ("orange", .orange), ("yellow", .yellow), ("green", .green), ("mint", .mint),
        ("teal", .teal), ("blue", .blue), ("indigo", .indigo), ("purple", .purple), ("pink", .pink),
    ]

    static func color(_ name: String) -> Color {
        all.first { $0.name == name }?.color ?? .indigo
    }
}

/// A rounded chip: coloured icon, name, divider and count. Filled with the tag colour when selected.
struct TagChip: View {
    let title: String
    let symbol: String
    let color: Color
    let count: Int
    let selected: Bool
    var action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 10) {
                Image(systemName: symbol)
                    .font(.body.weight(.semibold))
                    .foregroundStyle(selected ? .white : color)
                Text(title).font(.headline)
                Rectangle().fill(.secondary.opacity(0.4)).frame(width: 1, height: 18)
                Text("\(count)").font(.subheadline.monospacedDigit()).foregroundStyle(selected ? .white.opacity(0.85) : .secondary)
            }
            .foregroundStyle(selected ? .white : .primary)
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(selected ? AnyShapeStyle(color) : AnyShapeStyle(.fill.tertiary), in: .rect(cornerRadius: 18))
        }
        .buttonStyle(.plain)
        .animation(.snappy(duration: 0.2), value: selected)
    }
}

/// Pick which tags a title or a favorite chapter has, and make new ones on the spot.
struct EntryTagsSheet<Item: Taggable>: View {
    let entry: Item
    @Environment(\.modelContext) private var context
    @Environment(\.dismiss) private var dismiss
    @Query(sort: \LibraryCategory.order) private var tags: [LibraryCategory]
    @State private var newName = ""
    @State private var newColor = "indigo"

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(tags) { tag in
                        let on = entry.categoryIds.contains(tag.id)
                        Button {
                            if on { entry.categoryIds.removeAll { $0 == tag.id } } else { entry.categoryIds.append(tag.id) }
                        } label: {
                            HStack {
                                Image(systemName: "square.grid.2x2").foregroundStyle(TagColor.color(tag.colorName))
                                Text(tag.name).foregroundStyle(.primary)
                                Spacer()
                                if on { Image(systemName: "checkmark").foregroundStyle(.tint) }
                            }
                        }
                    }
                } header: {
                    Text(entry.displayTitle).lineLimit(1)
                }

                Section("New Tag") {
                    TextField("Name", text: $newName).submitLabel(.done).onSubmit(add)
                    ColorRow(selection: $newColor)
                    Button("Create and Add", action: add)
                        .disabled(newName.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
            .navigationTitle("Tags")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
        .presentationDetents([.medium, .large])
    }

    private func add() {
        let name = newName.trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty else { return }
        let tag = LibraryCategory(name: name, order: (tags.map(\.order).max() ?? -1) + 1, colorName: newColor)
        context.insert(tag)
        entry.categoryIds.append(tag.id)
        newName = ""
    }
}

/// Gives several titles a tag at once, or takes it from all of them.
struct ManyTagsSheet: View {
    let entries: [LibraryEntry]
    @Environment(\.dismiss) private var dismiss
    @Query(sort: \LibraryCategory.order) private var tags: [LibraryCategory]

    var body: some View {
        NavigationStack {
            List {
                if tags.isEmpty {
                    Text("Make tags with Edit Tags in the library menu first.").foregroundStyle(.secondary)
                }
                ForEach(tags) { tag in
                    let count = entries.filter { $0.categoryIds.contains(tag.id) }.count
                    Button {
                        let add = count < entries.count
                        for entry in entries {
                            if !add { entry.categoryIds.removeAll { $0 == tag.id } }
                            else if !entry.categoryIds.contains(tag.id) { entry.categoryIds.append(tag.id) }
                        }
                    } label: {
                        HStack {
                            Image(systemName: "square.grid.2x2").foregroundStyle(TagColor.color(tag.colorName))
                            Text(tag.name).foregroundStyle(.primary)
                            Spacer()
                            // A line means only some of them have it.
                            if count > 0 { Image(systemName: count == entries.count ? "checkmark" : "minus").foregroundStyle(.tint) }
                        }
                    }
                }
            }
            .navigationTitle("\(entries.count) Title\(entries.count == 1 ? "" : "s")")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
        .presentationDetents([.medium, .large])
    }
}

struct ColorRow: View {
    @Binding var selection: String

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 12) {
                ForEach(TagColor.all, id: \.name) { option in
                    Circle().fill(option.color).frame(width: 28, height: 28)
                        .overlay {
                            if selection == option.name { Image(systemName: "checkmark").font(.caption.bold()).foregroundStyle(.white) }
                        }
                        .onTapGesture { selection = option.name }
                }
            }
            .padding(.vertical, 4)
        }
    }
}

/// Create, rename, recolour, reorder and delete tags.
struct TagsManagerView: View {
    @Environment(\.modelContext) private var context
    @Environment(\.dismiss) private var dismiss
    @Query(sort: \LibraryCategory.order) private var tags: [LibraryCategory]
    @State private var newName = ""
    @State private var newColor = "indigo"
    @State private var editing: LibraryCategory?

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(tags) { tag in
                        Button { editing = tag } label: {
                            HStack {
                                Image(systemName: "square.grid.2x2").foregroundStyle(TagColor.color(tag.colorName))
                                Text(tag.name).foregroundStyle(.primary)
                                Spacer()
                                Image(systemName: "chevron.right").font(.footnote).foregroundStyle(.tertiary)
                            }
                        }
                        .swipeActions { Button("Delete", role: .destructive) { delete(tag) } }
                    }
                    .onMove(perform: move)
                } footer: {
                    Text("Tags group titles in your library and favorite chapters. Touch and hold one to tag it.")
                }

                Section("New Tag") {
                    TextField("Name", text: $newName).submitLabel(.done).onSubmit(add)
                    ColorRow(selection: $newColor)
                    Button("Add", action: add).disabled(newName.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
            .navigationTitle("Tags")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
                ToolbarItem(placement: .topBarLeading) { EditButton() }
            }
            .sheet(item: $editing) { tag in EditTagSheet(tag: tag) }
        }
    }

    private func add() {
        let name = newName.trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty else { return }
        context.insert(LibraryCategory(name: name, order: (tags.map(\.order).max() ?? -1) + 1, colorName: newColor))
        newName = ""
    }

    private func delete(_ tag: LibraryCategory) {
        let id = tag.id
        let entries = (try? context.fetch(FetchDescriptor<LibraryEntry>())) ?? []
        for entry in entries where entry.categoryIds.contains(id) { entry.categoryIds.removeAll { $0 == id } }
        let favorites = (try? context.fetch(FetchDescriptor<FavoriteChapter>())) ?? []
        for favorite in favorites where favorite.categoryIds.contains(id) { favorite.categoryIds.removeAll { $0 == id } }
        if UserDefaults.standard.string(forKey: "library.category") == id { UserDefaults.standard.set("", forKey: "library.category") }
        context.delete(tag)
    }

    private func move(from source: IndexSet, to destination: Int) {
        var list = tags
        list.move(fromOffsets: source, toOffset: destination)
        for (index, tag) in list.enumerated() { tag.order = index }
    }
}

private struct EditTagSheet: View {
    let tag: LibraryCategory
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var color = "indigo"

    var body: some View {
        NavigationStack {
            Form {
                TextField("Name", text: $name)
                ColorRow(selection: $color)
            }
            .navigationTitle("Edit Tag")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        let trimmed = name.trimmingCharacters(in: .whitespaces)
                        if !trimmed.isEmpty { tag.name = trimmed }
                        tag.colorName = color
                        dismiss()
                    }
                }
            }
            .onAppear {
                name = tag.name
                color = tag.colorName
            }
        }
        .presentationDetents([.medium])
    }
}
