import Charts
import SwiftData
import SwiftUI

/// How much was read: today, the last weeks and in total. It holds counts only, no titles.
struct StatisticsView: View {
    @Environment(\.modelContext) private var context
    @Query private var records: [ReadingDay]
    @AppStorage(PrivateReading.key) private var privately = false
    @State private var selected: Date?
    @State private var resetting = false

    var body: some View {
        let stats = ReadingStats(records.map { ($0.day, $0.pages, $0.chapters, $0.seconds) })
        let month = stats.last(30)
        let streaks = stats.streaks()
        List {
            if stats.days.isEmpty {
                ContentUnavailableView("Nothing Read Yet", systemImage: "chart.bar",
                                       description: Text("Pages you read are counted here, from now on."))
            } else {
                Section {
                    chart(month)
                } header: {
                    Text("Pages a Day, Last 30 Days")
                } footer: {
                    if privately { Text("Private Reading is on, so nothing is being counted.") }
                }

                section("Today", ReadingStats.total(Array(month.suffix(1))))
                section("Last 7 Days", ReadingStats.total(Array(month.suffix(7))))
                section("Last 30 Days", ReadingStats.total(month))
                section("All Time", ReadingStats.total(stats.days))

                Section("Streak") {
                    LabeledContent("Current", value: days(streaks.current))
                    LabeledContent("Longest", value: days(streaks.longest))
                }

                Section {
                    Button("Reset Statistics…", role: .destructive) { resetting = true }
                }
            }
        }
        .navigationTitle("Statistics")
        .confirmationDialog("Reset all statistics?", isPresented: $resetting, titleVisibility: .visible) {
            Button("Reset", role: .destructive) { records.forEach { context.delete($0) } }
        } message: {
            Text("Your history and reading progress stay.")
        }
    }

    private func chart(_ month: [ReadingStats.Day]) -> some View {
        let picked = selected.flatMap { date in month.first { Calendar.current.isDate($0.date, inSameDayAs: date) } }
        return VStack(alignment: .leading, spacing: 8) {
            // The tapped day, else the whole month's average.
            Group {
                if let picked {
                    Text("\(picked.date.formatted(.dateTime.day().month(.abbreviated))): \(picked.pages) pages, \(duration(picked.seconds))")
                } else {
                    Text("\(ReadingStats.total(month).pages / max(month.count, 1)) pages a day on average. Touch a bar for its day.")
                }
            }
            .font(.footnote)
            .foregroundStyle(.secondary)
            Chart(month) { day in
                BarMark(x: .value("Day", day.date, unit: .day), y: .value("Pages", day.pages), width: .ratio(0.7))
                    .cornerRadius(4)
                    .foregroundStyle(Color.accentColor)
                    .opacity(picked == nil || picked == day ? 1 : 0.4)
            }
            .chartXSelection(value: $selected)
            .chartXAxis {
                AxisMarks(values: .stride(by: .day, count: 7)) {
                    AxisValueLabel(format: .dateTime.day().month(.abbreviated))
                }
            }
            .frame(height: 180)
        }
        .padding(.vertical, 4)
    }

    private func section(_ title: String, _ total: (pages: Int, chapters: Int, seconds: Int)) -> some View {
        Section(title) {
            LabeledContent("Pages", value: total.pages.formatted())
            LabeledContent("Chapters Finished", value: total.chapters.formatted())
            LabeledContent("Time Reading", value: duration(total.seconds))
        }
    }

    private func days(_ count: Int) -> String { count == 1 ? "1 day" : "\(count) days" }

    private func duration(_ seconds: Int) -> String {
        if seconds < 60 { return seconds == 0 ? "0 min" : "under 1 min" }
        return Duration.seconds(seconds).formatted(.units(allowed: [.hours, .minutes], width: .abbreviated))
    }
}
