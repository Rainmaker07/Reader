import SwiftData
import SwiftUI

struct HistoryView: View {
    @Environment(\.modelContext) private var context
    @Query(sort: \ChapterProgress.updatedAt, order: .reverse) private var allRecords: [ChapterProgress]
    private let access = ContentAccess.shared

    /// Adult titles are left out when the app was opened with the restricted passcode.
    private var records: [ChapterProgress] { access.restricted ? allRecords.filter { access.allows($0) } : allRecords }

    /// Latest record per title, grouped by day.
    private func grouped(_ records: [ChapterProgress]) -> [(day: Date, items: [ChapterProgress])] {
        var seen = Set<String>()
        let latest = records.filter { seen.insert($0.mangaKey).inserted }
        let byDay = Dictionary(grouping: latest) { Calendar.current.startOfDay(for: $0.updatedAt) }
        return byDay.keys.sorted(by: >).map { ($0, byDay[$0] ?? []) }
    }

    var body: some View {
        let records = records
        List {
            ForEach(grouped(records), id: \.day) { group in
                Section {
                    ForEach(group.items) { record in
                        if let manga = record.manga {
                            NavigationLink(value: manga) { row(record) }
                                .swipeActions {
                                    Button("Remove", role: .destructive) { remove(record) }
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
            if !records.isEmpty {
                Menu {
                    Button("Clear History", systemImage: "trash", role: .destructive) {
                        // Hidden records stay: clearing from the restricted profile only clears what it can see.
                        delete(records)
                    }
                } label: {
                    Image(systemName: "ellipsis")
                }
            }
        }
        .mangaNavigation()
    }

    private func row(_ record: ChapterProgress) -> some View {
        HStack(spacing: 12) {
            CoverCard(title: "", coverURL: record.coverURLString.flatMap(URL.init(string:)), sourceId: record.sourceId)
                .frame(width: 52)
            VStack(alignment: .leading, spacing: 3) {
                Text(record.mangaTitle).font(.body.weight(.semibold)).lineLimit(1)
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

    private func remove(_ record: ChapterProgress) {
        let key = record.mangaKey
        delete(records.filter { $0.mangaKey == key })
    }

    /// The history is also what marks chapters as read, so the library's unread counts are worked out again.
    private func delete(_ gone: [ChapterProgress]) {
        let keys = Set(gone.map(\.mangaKey))
        gone.forEach { context.delete($0) }
        try? context.save()
        LibraryUpdater.recount(context: context, keys: keys)
    }
}
