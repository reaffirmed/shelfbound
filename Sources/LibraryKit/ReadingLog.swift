import Foundation
import ShelfCore

/// Time spent reading, by day, kept on the device for Reading insights. Nothing leaves
/// the device except through the person's own backups and sync folder.
public struct ReadingLog: Codable, Sendable, Hashable {
    public struct Day: Codable, Sendable, Hashable {
        public var seconds: Double = 0
        public var chapters: Int = 0
        public var words: Int = 0
        public var pages: Int = 0
        /// Seconds per work, by `WorkKey.id`.
        public var works: [String: Double] = [:]
        public init() {}

        mutating func add(_ other: Day) {
            seconds += other.seconds
            chapters += other.chapters
            words += other.words
            pages += other.pages
            works.merge(other.works, uniquingKeysWith: +)
        }
    }

    /// Days as "2026-11-29" in the device's time zone.
    public var days: [String: Day] = [:]

    public init() {}

    public static func dayKey(_ date: Date, calendar: Calendar = .current) -> String {
        let c = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", c.year ?? 0, c.month ?? 0, c.day ?? 0)
    }

    /// Adds reading time, capped per entry so a reader left open overnight doesn't count.
    public mutating func addTime(_ seconds: Double, work: WorkKey, at date: Date = Date()) {
        let s = min(max(0, seconds), 600)
        guard s > 0 else { return }
        let key = Self.dayKey(date)
        days[key, default: Day()].seconds += s
        days[key, default: Day()].works[work.id, default: 0] += s
    }

    public mutating func addChapter(words: Int = 0, pages: Int = 0, at date: Date = Date()) {
        let key = Self.dayKey(date)
        days[key, default: Day()].chapters += 1
        days[key, default: Day()].words += max(0, words)
        days[key, default: Day()].pages += max(0, pages)
    }

    /// Several devices' logs as one.
    public static func combined(_ logs: [ReadingLog]) -> ReadingLog {
        var out = ReadingLog()
        for log in logs {
            for (key, day) in log.days { out.days[key, default: Day()].add(day) }
        }
        return out
    }
}

/// What Reading insights shows.
public struct ReadingInsights: Sendable, Hashable {
    public struct Total: Sendable, Hashable {
        public var seconds: Double = 0
        public var chapters = 0
        public var words = 0
        public var pages = 0
        public var days = 0
    }

    public struct DayPoint: Sendable, Hashable, Identifiable {
        public var date: Date
        public var minutes: Double
        public var id: Date { date }
    }

    public var today = Total()
    public var week = Total()
    public var month = Total()
    public var allTime = Total()
    /// Days in a row with some reading, up to today (or yesterday, if not yet today).
    public var currentStreak = 0
    public var longestStreak = 0
    /// The last 30 days, oldest first, for the chart.
    public var lastThirtyDays: [DayPoint] = []
    /// Works by time spent, most first.
    public var topWorks: [(id: String, seconds: Double)] = []

    public static func == (a: ReadingInsights, b: ReadingInsights) -> Bool {
        a.today == b.today && a.week == b.week && a.month == b.month && a.allTime == b.allTime
            && a.currentStreak == b.currentStreak && a.longestStreak == b.longestStreak
            && a.lastThirtyDays == b.lastThirtyDays && a.topWorks.map(\.id) == b.topWorks.map(\.id)
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(allTime.seconds)
        hasher.combine(currentStreak)
    }

    public init(_ log: ReadingLog, now: Date = Date(), calendar: Calendar = .current) {
        func add(_ day: ReadingLog.Day, to total: inout Total) {
            total.seconds += day.seconds
            total.chapters += day.chapters
            total.words += day.words
            total.pages += day.pages
            if day.seconds > 0 || day.chapters > 0 { total.days += 1 }
        }
        let today = calendar.startOfDay(for: now)
        var works: [String: Double] = [:]
        for day in log.days.values {
            add(day, to: &allTime)
            works.merge(day.works, uniquingKeysWith: +)
        }
        for offset in 0..<30 {
            guard let date = calendar.date(byAdding: .day, value: -offset, to: today) else { continue }
            let day = log.days[ReadingLog.dayKey(date, calendar: calendar)] ?? ReadingLog.Day()
            if offset == 0 { add(day, to: &self.today) }
            if offset < 7 { add(day, to: &week) }
            add(day, to: &month)
            lastThirtyDays.insert(DayPoint(date: date, minutes: day.seconds / 60), at: 0)
        }
        func active(_ date: Date) -> Bool {
            let day = log.days[ReadingLog.dayKey(date, calendar: calendar)]
            return (day?.seconds ?? 0) >= 60 || (day?.chapters ?? 0) > 0
        }
        var cursor = active(today) ? today : calendar.date(byAdding: .day, value: -1, to: today) ?? today
        while active(cursor) {
            currentStreak += 1
            guard let previous = calendar.date(byAdding: .day, value: -1, to: cursor) else { break }
            cursor = previous
        }
        let formatter = DateFormatter()
        formatter.calendar = calendar
        formatter.timeZone = calendar.timeZone
        formatter.dateFormat = "yyyy-MM-dd"
        formatter.locale = Locale(identifier: "en_US_POSIX")
        let activeDays = log.days.filter { $0.value.seconds >= 60 || $0.value.chapters > 0 }.keys
            .compactMap(formatter.date(from:)).sorted()
        var run = 0
        var last: Date?
        for date in activeDays {
            if let last, let next = calendar.date(byAdding: .day, value: 1, to: last), calendar.isDate(next, inSameDayAs: date) {
                run += 1
            } else {
                run = 1
            }
            longestStreak = max(longestStreak, run)
            last = date
        }
        longestStreak = max(longestStreak, currentStreak)
        topWorks = works.sorted { $0.value > $1.value }.prefix(10).map { ($0.key, $0.value) }
    }
}
