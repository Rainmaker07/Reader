import SwiftData
import SwiftUI

/// The speed of automatic scrolling, from 1 to 10.
enum ScrollSpeed {
    static let range = 1.0...10.0
    static func points(_ speed: Double) -> Double { 20 + speed * 20 }
    static func secondsPerPage(_ speed: Double) -> Double { 22 - speed * 2 }
}

/// How the reader looks and behaves, in a sheet over the page so changes can be seen right away.
struct ReaderOptions: View {
    /// Nil follows the general settings.
    @Binding var mode: ReadingMode?
    let automatic: ReadingMode
    let isStrip: Bool
    let title: String
    @Environment(\.dismiss) private var dismiss
    @AppStorage("reader.dimming") private var dimming = 0.0
    @AppStorage("reader.cropBorders") private var cropBorders = false
    @AppStorage("reader.scrollSpeed") private var speed = 3.0
    @AppStorage("reader.stripTaps") private var stripTaps = true
    @AppStorage("reader.pullToNext") private var pullToNext = true
    @AppStorage("reader.keepAwake") private var keepAwake = true
    @AppStorage(PrivateReading.key) private var privately = false

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Picker("Reading Mode", selection: $mode) {
                        Text("Automatic (\(automatic.label))").tag(ReadingMode?.none)
                        ForEach(ReadingMode.allCases) { Label($0.label, systemImage: $0.symbol).tag(ReadingMode?.some($0)) }
                    }
                } footer: {
                    Text("Remembered for \(title).")
                }

                Section("Page") {
                    HStack(spacing: 14) {
                        Image(systemName: "sun.min").foregroundStyle(.secondary)
                        Slider(value: Binding(get: { 1 - dimming }, set: { dimming = 1 - $0 }), in: 0.2...1, step: 0.02)
                            .accessibilityLabel("Brightness")
                        Image(systemName: "sun.max").foregroundStyle(.secondary)
                    }
                    if !isStrip { Toggle("Crop Borders", isOn: $cropBorders) }
                    if isStrip { Toggle("Tap Top or Bottom to Scroll", isOn: $stripTaps) }
                    Toggle("Scroll On to Next Chapter", isOn: $pullToNext)
                }

                Section {
                    HStack(spacing: 14) {
                        Image(systemName: "tortoise").foregroundStyle(.secondary)
                        Slider(value: $speed, in: ScrollSpeed.range, step: 1).accessibilityLabel("Auto-scroll speed")
                        Image(systemName: "hare").foregroundStyle(.secondary)
                    }
                } header: {
                    Text("Auto-Scroll Speed")
                } footer: {
                    Text(isStrip ? "Start it from the \u{22EF} menu. Tap the middle of the screen to pause."
                         : "Turns the page every \(Int(ScrollSpeed.secondsPerPage(speed))) seconds. Start it from the \u{22EF} menu, and tap the middle of the screen to pause.")
                }

                Section {
                    Toggle("Keep Screen Awake", isOn: $keepAwake)
                    Toggle("Private Reading", isOn: $privately)
                } footer: {
                    Text("With Private Reading on, nothing you read is added to your history, progress or statistics.")
                }
            }
            .navigationTitle("Reader Options")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
        .presentationDetents([.medium, .large])
    }
}

/// The title's chapters, to jump to another one without leaving the reader.
struct ReaderChapterList: View {
    let chapters: [Chapter]
    let current: String
    let open: (Chapter) -> Void
    @Environment(\.dismiss) private var dismiss
    @Query private var progress: [ChapterProgress]
    @State private var query = ""

    init(mangaKey: String, chapters: [Chapter], current: String, open: @escaping (Chapter) -> Void) {
        self.chapters = chapters
        self.current = current
        self.open = open
        _progress = Query(filter: #Predicate<ChapterProgress> { $0.mangaKey == mangaKey })
    }

    var body: some View {
        let records = Dictionary(progress.map { ($0.chapterId, $0) }, uniquingKeysWith: { a, _ in a })
        let text = query.trimmingCharacters(in: .whitespaces)
        let shown = text.isEmpty ? chapters : chapters.filter { $0.displayTitle.localizedCaseInsensitiveContains(text) }
        NavigationStack {
            ScrollViewReader { proxy in
                List {
                    ForEach(shown) { chapter in
                        Button {
                            dismiss()
                            open(chapter)
                        } label: { row(chapter, records[chapter.id]) }
                        .listRowBackground(chapter.id == current ? Color.accentColor.opacity(0.18) : nil)
                        .id(chapter.id)
                    }
                }
                .onAppear { proxy.scrollTo(current, anchor: .center) }
            }
            .searchable(text: $query, prompt: "Find a chapter")
            .navigationTitle("Chapters")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
        .presentationDetents([.medium, .large])
    }

    private func row(_ chapter: Chapter, _ record: ChapterProgress?) -> some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(chapter.displayTitle)
                    .foregroundStyle(record?.completed == true && chapter.id != current ? .secondary : .primary)
                    .lineLimit(2)
                if !chapter.group.isEmpty { Text(chapter.group).font(.caption).foregroundStyle(.secondary).lineLimit(1) }
            }
            Spacer()
            if chapter.id == current {
                Image(systemName: "book.fill").foregroundStyle(.tint).accessibilityLabel("Open now")
            } else if record?.completed == true {
                Image(systemName: "checkmark.circle.fill").foregroundStyle(.secondary).accessibilityLabel("Read")
            } else if let record, record.pageCount > 0 {
                Text("\(record.page + 1)/\(record.pageCount)").font(.caption.monospacedDigit()).foregroundStyle(.tint)
            }
        }
        .contentShape(.rect)
    }
}

/// Shown with the bars while automatic scrolling is paused by them.
struct AutoScrollBar: View {
    @AppStorage("reader.scrollSpeed") private var speed = 3.0
    let resume: () -> Void
    let stop: () -> Void

    var body: some View {
        HStack(spacing: 14) {
            Button(action: resume) { Label("Resume", systemImage: "play.fill") }
            Button { speed = max(speed - 1, ScrollSpeed.range.lowerBound) } label: { Image(systemName: "minus").frame(width: 28, height: 28) }
                .accessibilityLabel("Slower")
            Text("\(Int(speed))").font(.subheadline.monospacedDigit().weight(.semibold)).frame(minWidth: 18)
            Button { speed = min(speed + 1, ScrollSpeed.range.upperBound) } label: { Image(systemName: "plus").frame(width: 28, height: 28) }
                .accessibilityLabel("Faster")
            Button(action: stop) { Image(systemName: "stop.fill").frame(width: 28, height: 28) }
                .accessibilityLabel("Stop Auto-Scroll")
        }
        .font(.subheadline.weight(.semibold))
        .buttonStyle(.plain)
        .padding(.horizontal, 18)
        .padding(.vertical, 8)
        .glassEffect(.regular, in: .capsule)
    }
}
