import Foundation
import SwiftData

/// Counts what is read while the reader is open. Added to the day's record now and then, not at every page.
@MainActor
final class ReadingClock {
    private var pages = 0
    private var chapters = 0
    private var seconds = 0.0
    private var seen: Set<String> = []
    private var lastTurn: Date?

    /// Longer than this on one page is a phone that was put down.
    static let longestPage = 120.0

    /// A page is on screen. Going back to one doesn't count it again.
    func turned(to page: Int, of chapter: String, at now: Date = .now) {
        rest(at: now)
        lastTurn = now
        if seen.insert("\(chapter)#\(page)").inserted { pages += 1 }
    }

    func finished(_ chapter: String) {
        if seen.insert("\(chapter)#end").inserted { chapters += 1 }
    }

    /// The reader closed or the app was left.
    func rest(at now: Date = .now) {
        if let lastTurn { seconds += min(max(0, now.timeIntervalSince(lastTurn)), Self.longestPage) }
        lastTurn = nil
    }

    /// Takes what was counted since the last time.
    func take() -> (pages: Int, chapters: Int, seconds: Int) {
        let whole = Int(seconds)
        defer { (pages, chapters, seconds) = (0, 0, seconds - Double(whole)) }
        return (pages, chapters, whole)
    }

    func save(in context: ModelContext) {
        let read = take()
        guard read != (0, 0, 0) else { return }
        let today = ReadingStats.name(of: .now)
        let day = (try? context.fetch(FetchDescriptor<ReadingDay>(predicate: #Predicate { $0.day == today })).first) ?? {
            let new = ReadingDay(day: today)
            context.insert(new)
            return new
        }()
        day.pages += read.pages
        day.chapters += read.chapters
        day.seconds += read.seconds
    }
}

/// Sums and streaks of the days read.
struct ReadingStats {
    struct Day: Identifiable, Equatable {
        var date: Date
        var pages: Int
        var chapters: Int
        var seconds: Int
        var id: Date { date }
    }

    let days: [Day]
    private let calendar: Calendar

    init(_ records: [(day: String, pages: Int, chapters: Int, seconds: Int)], calendar: Calendar = .current) {
        self.calendar = calendar
        days = records.compactMap { record in
            Self.date(of: record.day, calendar: calendar).map {
                Day(date: $0, pages: record.pages, chapters: record.chapters, seconds: record.seconds)
            }
        }.sorted { $0.date < $1.date }
    }

    static func name(of date: Date, calendar: Calendar = .current) -> String {
        var gregorian = Calendar(identifier: .gregorian)
        gregorian.timeZone = calendar.timeZone
        let parts = gregorian.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
    }

    static func date(of name: String, calendar: Calendar = .current) -> Date? {
        let parts = name.split(separator: "-").compactMap { Int($0) }
        guard parts.count == 3 else { return nil }
        var gregorian = Calendar(identifier: .gregorian)
        gregorian.timeZone = calendar.timeZone
        return gregorian.date(from: DateComponents(year: parts[0], month: parts[1], day: parts[2]))
    }

    /// The last `count` days with today last, with zeros for days nothing was read.
    func last(_ count: Int, from now: Date = .now) -> [Day] {
        let known = Dictionary(days.map { (calendar.startOfDay(for: $0.date), $0) }, uniquingKeysWith: { a, _ in a })
        let today = calendar.startOfDay(for: now)
        return (0..<count).reversed().compactMap { back in
            calendar.date(byAdding: .day, value: -back, to: today).map { date in
                known[calendar.startOfDay(for: date)] ?? Day(date: date, pages: 0, chapters: 0, seconds: 0)
            }
        }
    }

    static func total(_ days: [Day]) -> (pages: Int, chapters: Int, seconds: Int) {
        days.reduce((0, 0, 0)) { ($0.0 + $1.pages, $0.1 + $1.chapters, $0.2 + $1.seconds) }
    }

    /// Days read in a row. The current run still counts when nothing has been read yet today.
    func streaks(now: Date = .now) -> (current: Int, longest: Int) {
        let read = days.filter { $0.pages > 0 }.map { calendar.startOfDay(for: $0.date) }
        var longest = 0, run = 0
        var previous: Date?
        for day in read {
            let follows = previous.flatMap { calendar.date(byAdding: .day, value: 1, to: $0) }.map { calendar.isDate($0, inSameDayAs: day) } ?? false
            run = follows ? run + 1 : 1
            longest = max(longest, run)
            previous = day
        }
        guard let previous, let gap = calendar.dateComponents([.day], from: previous, to: calendar.startOfDay(for: now)).day, gap <= 1 else {
            return (0, longest)
        }
        return (run, longest)
    }
}
