import SwiftData
import SwiftUI

/// Downloaded chapters, the download queue, and offline storage settings.
struct DownloadsView: View {
    private let downloads = DownloadManager.shared
    @AppStorage("downloads.deleteAfterRead") private var deleteAfterRead = false
    @AppStorage(ContentAccess.hideInLibraryKey) private var hideAdult = false
    @State private var confirmDeleteAll = false
    @State private var confirmCancelAll = false
    /// The title whose downloads are about to be deleted.
    @State private var deleting: (key: String, title: String)?
    @Query private var entries: [LibraryEntry]

    private struct MangaGroup: Identifiable {
        let id: String
        let title: String
        let records: [DownloadManager.Record]
    }

    private let access = ContentAccess.shared

    /// Names given in the library, by title key.
    private var names: [String: (given: String, original: String)] {
        Dictionary(entries.compactMap { entry in entry.customTitle.map { (entry.key, ($0, entry.title)) } }, uniquingKeysWith: { a, _ in a })
    }

    /// A waiting chapter's "Title · Chapter", with the library's name for the title.
    private func label(_ id: String) -> String {
        let text = downloads.titles[id] ?? id
        guard let name = names.first(where: { id.hasPrefix($0.key + "|") })?.value, text.hasPrefix(name.original) else { return text }
        return name.given + text.dropFirst(name.original.count)
    }

    private var groups: [MangaGroup] {
        let names = names
        return Dictionary(grouping: downloads.records.values.filter { access.lists($0, hideAdult: hideAdult) }, by: \.mangaKey)
            .map { key, records in
                MangaGroup(id: key, title: names[key]?.given ?? records.first?.mangaTitle ?? key,
                      records: records.sorted { ($0.chapterNumber ?? 0, $0.completedAt) > ($1.chapterNumber ?? 0, $1.completedAt) })
            }
            .sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
    }

    private var activeIds: [String] { downloads.activeIds.filter { downloads.isVisible($0, hideAdult: hideAdult) } }

    private var failedIds: [String] { downloads.errors.keys.filter { downloads.isVisible($0, hideAdult: hideAdult) }.sorted() }

    var body: some View {
        let groups = groups, activeIds = activeIds, failedIds = failedIds
        List {
            if !activeIds.isEmpty {
                Section {
                    ForEach(activeIds, id: \.self) { id in
                        let state = downloads.progress[id] ?? .init()
                        VStack(alignment: .leading, spacing: 6) {
                            Text(label(id)).lineLimit(2)
                            if state.isQueued {
                                Text(downloads.waitsForWifi(id) ? "Waiting for Wi-Fi…" : "Waiting…").font(.caption).foregroundStyle(.secondary)
                            } else {
                                ProgressView(value: Double(state.done), total: Double(max(state.total, 1)))
                                Text("\(state.done) of \(state.total) pages").font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        .swipeActions {
                            Button("Cancel", role: .destructive) { downloads.cancel(id) }
                        }
                    }
                } header: {
                    HStack {
                        Text("Downloading")
                        Spacer()
                        Button("Cancel All") { confirmCancelAll = true }
                            .font(.caption.weight(.semibold))
                            .textCase(nil)
                    }
                }
            }

            if !failedIds.isEmpty {
                Section {
                    ForEach(failedIds, id: \.self) { id in
                        HStack {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(label(id)).lineLimit(2)
                                Text(downloads.errors[id] ?? "").font(.caption).foregroundStyle(.red)
                            }
                            Spacer()
                            Button("Retry") { downloads.retry(id) }.buttonStyle(.glass)
                        }
                        .swipeActions {
                            Button("Dismiss") { downloads.clearError(id) }
                        }
                    }
                } header: {
                    HStack {
                        Text("Failed")
                        Spacer()
                        Button("Retry All") { failedIds.forEach { downloads.retry($0) } }
                            .font(.caption.weight(.semibold))
                            .textCase(nil)
                    }
                }
            }

            ForEach(groups) { group in
                Section {
                    ForEach(group.records) { record in
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(record.chapterTitle).lineLimit(2)
                                Text("\(record.pageCount) pages · \(ByteCountFormatter.string(fromByteCount: record.bytes, countStyle: .file))")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            Image(systemName: "arrow.down.circle.fill").foregroundStyle(.green)
                        }
                        .swipeActions {
                            Button("Delete", role: .destructive) { downloads.delete(record.id) }
                        }
                    }
                } header: {
                    HStack {
                        if let manga = group.records.first?.manga {
                            NavigationLink(value: manga) {
                                Text(group.title).font(.subheadline.weight(.semibold)).textCase(nil)
                            }
                        } else {
                            Text(group.title)
                        }
                        Spacer()
                        Button("Delete", role: .destructive) { deleting = (group.id, group.title) }
                            .font(.caption.weight(.semibold))
                            .textCase(nil)
                    }
                }
            }

            Section {
                Toggle("Delete After Reading", isOn: $deleteAfterRead)
                if !access.restricted {
                    LabeledContent("Storage Used", value: ByteCountFormatter.string(
                        fromByteCount: hideAdult ? groups.flatMap(\.records).reduce(0) { $0 + $1.bytes } : downloads.totalBytes, countStyle: .file))
                }
                // "Delete All" would also remove downloads this profile can't see.
                if !access.restricted, !downloads.records.isEmpty {
                    Button("Delete All Downloads", role: .destructive) { confirmDeleteAll = true }
                }
            } footer: {
                Text("Downloaded chapters can be read with no connection. Open a title and use the download button next to a chapter. New chapters can be downloaded by themselves: see Settings \u{203A} Downloads & Updates.")
            }
        }
        .navigationTitle("Downloads")
        .overlay {
            if groups.isEmpty && activeIds.isEmpty && failedIds.isEmpty {
                ContentUnavailableView {
                    Label("No Downloads", systemImage: "arrow.down.circle")
                } description: {
                    Text("Download chapters from a title's page to read them offline.")
                }
            }
        }
        .confirmationDialog("Cancel every waiting download?", isPresented: $confirmCancelAll, titleVisibility: .visible) {
            Button("Cancel Downloads", role: .destructive) { activeIds.forEach { downloads.cancel($0) } }
            Button("Keep Downloading", role: .cancel) {}
        }
        .confirmationDialog("Delete the downloads of “\(deleting?.title ?? "")”?",
                            isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }),
                            titleVisibility: .visible, presenting: deleting) { title in
            Button("Delete", role: .destructive) { downloads.delete(mangaKey: title.key) }
        }
        .confirmationDialog("Delete every downloaded chapter?", isPresented: $confirmDeleteAll, titleVisibility: .visible) {
            Button("Delete All", role: .destructive) {
                // Titles the setting hides are kept.
                if hideAdult { groups.forEach { downloads.delete(mangaKey: $0.id) } } else { downloads.deleteAll() }
            }
        }
    }
}

/// The download control shown at the end of a chapter row.
struct DownloadStateButton: View {
    let manga: Manga
    let chapter: Chapter
    private let downloads = DownloadManager.shared

    var body: some View {
        if manga.sourceId == LocalSource.sourceId {
            EmptyView()
        } else if downloads.isDownloaded(manga, chapter) {
            Image(systemName: "arrow.down.circle.fill")
                .foregroundStyle(.green)
                .accessibilityLabel("Downloaded")
        } else if let state = downloads.state(manga, chapter) {
            Button {
                downloads.cancel(DownloadManager.id(manga: manga, chapter: chapter))
            } label: {
                if state.isQueued {
                    Image(systemName: "clock")
                } else {
                    ZStack {
                        Circle().stroke(.quaternary, lineWidth: 2.5)
                        Circle()
                            .trim(from: 0, to: Double(state.done) / Double(max(state.total, 1)))
                            .stroke(.tint, style: StrokeStyle(lineWidth: 2.5, lineCap: .round))
                            .rotationEffect(.degrees(-90))
                        Image(systemName: "stop.fill").font(.system(size: 7))
                    }
                    .frame(width: 20, height: 20)
                }
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Cancel download")
        } else {
            Button {
                downloads.download([chapter], of: manga)
            } label: {
                Image(systemName: "arrow.down.circle")
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Download chapter")
        }
    }
}
