import SwiftData
import SwiftUI

struct HistoryView: View {
    @Environment(\.modelContext) private var context
    @Query(Self.reading) private var allRecords: [ChapterProgress]
    @Query private var entries: [LibraryEntry]
    @State private var clearing = false
    @AppStorage(PrivateReading.key) private var privately = false
    @AppStorage(ContentAccess.hideInLibraryKey) private var hideAdult = false
    /// The key and name of the title to remove, not a record: that is gone before the question has closed.
    @State private var removing: (key: String, title: String)?
    private let access = ContentAccess.shared

    /// What was read, the latest first. Chapters only marked as read carry no time. The rest of a record, with the
    /// title's saved details, is loaded when a row needs it.
    nonisolated private static var reading: FetchDescriptor<ChapterProgress> {
        let never = Date(timeIntervalSince1970: 0)
        var descriptor = FetchDescriptor<ChapterProgress>(predicate: #Predicate { $0.updatedAt > never },
                                                          sortBy: [SortDescriptor(\.updatedAt, order: .reverse)])
        descriptor.propertiesToFetch = [\.mangaKey, \.updatedAt]
        return descriptor
    }

    /// Adult titles are left out when the app was opened with the restricted passcode, or the setting hides them.
    private var records: [ChapterProgress] {
        guard access.restricted || hideAdult else { return allRecords }
        // Asked once a title: each answer reads the title's saved details.
        var known: [String: Bool] = [:]
        return allRecords.filter { record in
            if let answer = known[record.mangaKey] { return answer }
            let answer = access.lists(record, hideAdult: hideAdult)
            known[record.mangaKey] = answer
            return answer
        }
    }

    /// Latest record per title, grouped by day.
    private func grouped(_ records: [ChapterProgress]) -> [(day: Date, items: [ChapterProgress])] {
        var seen = Set<String>()
        let latest = records.filter { seen.insert($0.mangaKey).inserted }
        let byDay = Dictionary(grouping: latest) { Calendar.current.startOfDay(for: $0.updatedAt) }
        return byDay.keys.sorted(by: >).map { ($0, byDay[$0] ?? []) }
    }

    var body: some View {
        let records = records
        // Titles of the library go by their name and cover there.
        let library = Dictionary(entries.map { ($0.key, $0) }, uniquingKeysWith: { a, _ in a })
        List {
            if privately {
                Section {
                    Label("Private Reading is on. New reading isn't recorded.", systemImage: "eyeglasses")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
            ForEach(grouped(records), id: \.day) { group in
                Section {
                    ForEach(group.items) { record in
                        if let manga = record.manga {
                            NavigationLink(value: manga) { row(record, entry: library[record.mangaKey]) }
                                .swipeActions(allowsFullSwipe: false) {
                                    Button("Remove") { removing = (record.mangaKey, library[record.mangaKey]?.displayTitle ?? record.mangaTitle) }.tint(.red)
                                }
                        }
                    }
                } header: {
                    Text(dayTitle(group.day)).textCase(nil)
                }
            }
        }
        .overlay {
            if records.isEmpty {
                ContentUnavailableView("No History", systemImage: "clock",
                                       description: Text("Chapters you read show up here."))
            }
        }
        .navigationTitle("History")
        .toolbar {
            Menu {
                Toggle("Private Reading", systemImage: "eyeglasses", isOn: $privately)
                if !records.isEmpty {
                    Button("Clear History…", systemImage: "trash", role: .destructive) { clearing = true }
                }
            } label: {
                Image(systemName: "ellipsis")
            }
        }
        .confirmationDialog("Clear all history?", isPresented: $clearing, titleVisibility: .visible) {
            // Hidden records stay: clearing from the restricted profile only clears what it can see.
            Button("Clear History", role: .destructive) { clear() }
        } message: {
            Text("Every chapter you read becomes unread again, and your places in them are lost.")
        }
        .confirmationDialog("Remove “\(removing?.title ?? "")”?",
                            isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }),
                            titleVisibility: .visible, presenting: removing) { title in
            Button("Remove", role: .destructive) { remove(title.key) }
        } message: { _ in
            Text("Its chapters become unread again, and your places in them are lost.")
        }
        .mangaNavigation()
    }

    private func row(_ record: ChapterProgress, entry: LibraryEntry?) -> some View {
        HStack(spacing: 12) {
            CoverCard(title: "", coverURL: (entry?.coverURLString ?? record.coverURLString).flatMap(URL.init(string:)),
                      sourceId: record.sourceId, saved: entry?.manga)
                .frame(width: 52)
            VStack(alignment: .leading, spacing: 3) {
                Text(entry?.displayTitle ?? record.mangaTitle).font(.body.weight(.semibold)).lineLimit(1)
                Text(record.chapterTitle).font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
                HStack(spacing: 4) {
                    Text(record.updatedAt, style: .time)
                    if record.pageCount > 0 && !record.completed {
                        Text("· Page \(record.page + 1)/\(record.pageCount)")
                    } else if record.completed {
                        Text("· Finished")
                    }
                }
                .font(.caption)
                .foregroundStyle(.tertiary)
            }
        }
        .padding(.vertical, 2)
    }

    private func dayTitle(_ day: Date) -> String {
        let calendar = Calendar.current
        if calendar.isDateInToday(day) { return "Today" }
        if calendar.isDateInYesterday(day) { return "Yesterday" }
        return day.formatted(.dateTime.weekday(.wide).day().month(.wide))
    }

    /// Also forgets chapters that were only marked, which the list above doesn't hold.
    private func remove(_ key: String) {
        delete((try? context.fetch(FetchDescriptor<ChapterProgress>(predicate: #Predicate { $0.mangaKey == key }))) ?? [])
    }

    private func clear() {
        let seen = Set(records.map(\.mangaKey))
        let all = (try? context.fetch(FetchDescriptor<ChapterProgress>())) ?? []
        // Titles with only marked chapters count too, unless they are hidden.
        delete(all.filter { seen.contains($0.mangaKey) || access.lists($0, hideAdult: hideAdult) })
    }

    /// The history is also what marks chapters as read, so the library's unread counts are worked out again.
    private func delete(_ gone: [ChapterProgress]) {
        let keys = Set(gone.map(\.mangaKey))
        gone.forEach { context.delete($0) }
        try? context.save()
        LibraryUpdater.recount(context: context, keys: keys)
    }
}
