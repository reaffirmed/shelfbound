import Foundation
import ShelfCore

public enum UpdateInterval: String, Codable, Sendable, CaseIterable, Identifiable {
    case hourly, sixHours, daily, manual
    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .hourly: "Every hour"
        case .sixHours: "Every 6 hours"
        case .daily: "Once a day"
        case .manual: "Only when I ask"
        }
    }

    public var seconds: TimeInterval? {
        switch self {
        case .hourly: 3600
        case .sixHours: 6 * 3600
        case .daily: 24 * 3600
        case .manual: nil
        }
    }
}

/// What one update check found.
public struct UpdateReport: Sendable, Hashable {
    public struct Found: Sendable, Hashable {
        public var key: WorkKey
        public var title: String
        public var newChapters: [Chapter]
    }

    public var found: [Found] = []
    public var failures: [WorkKey: String] = [:]
    public var checked = 0

    public init() {}

    public var newChapterCount: Int { found.reduce(0) { $0 + $1.newChapters.count } }
}

public enum UpdateChecker {
    /// Why a fetched chapter list shouldn't replace the saved one, or nil when it's fine.
    /// A source returns an empty or much shorter list when the site sends a page it didn't
    /// expect (maintenance, a bot check, a redesign). Taking that list would wipe the work's
    /// chapters, and the next good check would then mark every unread chapter as new.
    public static func suspiciousList(_ fetched: [Chapter], replacing known: [Chapter]) -> String? {
        guard !known.isEmpty else { return nil }
        if fetched.isEmpty {
            return "The source returned no chapters. Kept the \(known.count) already saved."
        }
        if known.count >= 10, fetched.count * 2 < known.count {
            return "The source returned only \(fetched.count) of \(known.count) chapters. Kept the saved list."
        }
        return nil
    }

    /// Reading progress a self-hosted server keeps ("progress" sources): chapters it has as
    /// read are read here too, and a chapter part-way through on the server becomes the
    /// place to continue when there's no place here yet. Returns whether anything changed.
    @discardableResult
    public static func applySiteProgress(to record: inout WorkRecord, now: Date = Date()) -> Bool {
        let readThere = Set(record.chapters.filter { $0.read == true }.map(\.id))
        var changed = false
        if !readThere.isSubset(of: record.readChapterIDs) {
            record.readChapterIDs.formUnion(readThere)
            record.newChapterIDs.removeAll { readThere.contains($0) }
            if let found = record.newChapterFoundAt {
                let kept = found.filter { !readThere.contains($0.key) }
                record.newChapterFoundAt = kept.isEmpty ? nil : kept
            }
            changed = true
        }
        let placeIsDone = record.position.map { record.readChapterIDs.contains($0.chapterID) } ?? true
        if placeIsDone,
           let partway = record.readingOrder.first(where: { ($0.lastPage ?? 0) > 0 && $0.read != true && !record.readChapterIDs.contains($0.id) }),
           record.position?.chapterID != partway.id {
            record.position = ReadingPosition(chapterID: partway.id, chapterTitle: partway.title, progress: 0, page: partway.lastPage, updatedAt: now)
            changed = true
        }
        return changed
    }

    /// Merges a fresh chapter list into a record. Chapters not seen before are recorded as
    /// new, unless this is the first time the work's chapters were fetched. A list that
    /// `suspiciousList` rejects leaves the record as it was.
    ///
    /// Only chapters after the last one already known count as new, plus at most a few
    /// that slot in earlier (an extra like 12.5). Many unknown chapters before the last
    /// known one mean the source is filling back in a list it cut short, not new releases.
    @discardableResult
    public static func apply(_ fetched: [Chapter], to record: inout WorkRecord, now: Date = Date()) -> [Chapter] {
        if suspiciousList(fetched, replacing: record.chapters) != nil { return [] }
        let known = Set(record.chapters.map(\.id))
        let isFirstFetch = record.chapters.isEmpty
        record.chapters = fetched
        record.lastCheckedAt = now
        guard !isFirstFetch else { return [] }
        let lastKnown = fetched.lastIndex { known.contains($0.id) } ?? -1
        let unknown = fetched.indices.filter { !known.contains(fetched[$0].id) && !record.readChapterIDs.contains(fetched[$0].id) }
        let earlier = unknown.filter { $0 < lastKnown }
        let maxEarlier = 3
        let picked = unknown.filter { $0 > lastKnown || earlier.count <= maxEarlier }
        let new = picked.map { fetched[$0] }
        for chapter in new where !record.newChapterIDs.contains(chapter.id) {
            record.newChapterIDs.append(chapter.id)
            record.newChapterFoundAt = (record.newChapterFoundAt ?? [:]).merging([chapter.id: now]) { old, _ in old }
        }
        if !new.isEmpty { record.lastNewChapterAt = now }
        // Drop "new" marks for chapters the source removed.
        let current = Set(fetched.map(\.id))
        record.newChapterIDs.removeAll { !current.contains($0) }
        if let found = record.newChapterFoundAt {
            let kept = found.filter { current.contains($0.key) && record.newChapterIDs.contains($0.key) }
            record.newChapterFoundAt = kept.isEmpty ? nil : kept
        }
        return new
    }

    /// Fetches chapter lists for every work in the library and merges them into `state`.
    /// Works from the same source are checked one at a time (sources are rate-limited
    /// anyway); different sources run side by side.
    public static func check(
        _ state: LibraryState,
        only keys: Set<WorkKey>? = nil,
        now: Date = Date(),
        fetch: @escaping @Sendable (WorkKey) async throws -> [Chapter]
    ) async -> (LibraryState, UpdateReport) {
        let targets = state.library.filter { keys?.contains($0.key) ?? true }
        let bySource = Dictionary(grouping: targets.map(\.key), by: \.sourceID)

        let results: [(WorkKey, Result<[Chapter], Error>)] = await withTaskGroup(of: [(WorkKey, Result<[Chapter], Error>)].self) { group in
            for (_, keys) in bySource {
                group.addTask {
                    var out: [(WorkKey, Result<[Chapter], Error>)] = []
                    for key in keys {
                        if Task.isCancelled { break }
                        do { out.append((key, .success(try await fetch(key)))) } catch { out.append((key, .failure(error))) }
                    }
                    return out
                }
            }
            var all: [(WorkKey, Result<[Chapter], Error>)] = []
            for await part in group { all += part }
            return all
        }

        var state = state
        var report = UpdateReport()
        for (key, result) in results {
            report.checked += 1
            switch result {
            case let .success(chapters):
                guard var record = state[key] else { continue }
                if let problem = suspiciousList(chapters, replacing: record.chapters) {
                    report.failures[key] = problem
                    continue
                }
                let new = apply(chapters, to: &record, now: now)
                state[key] = record
                if !new.isEmpty {
                    report.found.append(.init(key: key, title: record.title, newChapters: new))
                }
            case let .failure(error):
                report.failures[key] = (error as? LocalizedError)?.errorDescription ?? String(describing: error)
            }
        }
        report.found.sort { $0.title < $1.title }
        state.lastUpdateCheck = now
        return (state, report)
    }

    /// Notification text for a report: "Hollow Tide: 2 new chapters", or a summary for several works.
    /// One alert to post. Works get their own alert, grouped by work on the phone and
    /// the watch, until there are too many; then one summary covers the lot.
    public struct Alert: Sendable, Hashable {
        public var id: String
        public var title: String
        public var body: String
        /// The work the alert is about, for its actions; nil for a summary.
        public var key: WorkKey?
        public var chapterIDs: [String]
        /// Groups alerts in Notification Center and on Apple Watch.
        public var thread: String
    }

    public static func alerts(_ report: UpdateReport, maxSeparate: Int = 4) -> [Alert] {
        guard !report.found.isEmpty else { return [] }
        if report.found.count > maxSeparate, let text = notificationText(report) {
            return [Alert(id: "updates-summary", title: text.title, body: text.body, key: nil, chapterIDs: [], thread: "updates")]
        }
        return report.found.map { found in
            let n = found.newChapters.count
            let body: String
            if n == 1 {
                body = found.newChapters.first?.title ?? "1 new chapter"
            } else {
                let latest = found.newChapters.last?.title
                body = "\(n) new chapters" + (latest.map { ", up to \($0)" } ?? "")
            }
            return Alert(id: "updates-\(found.key.id)", title: found.title, body: body, key: found.key,
                         chapterIDs: found.newChapters.map(\.id), thread: "work-\(found.key.id)")
        }
    }

    public static func notificationText(_ report: UpdateReport) -> (title: String, body: String)? {
        guard !report.found.isEmpty else { return nil }
        if report.found.count == 1, let only = report.found.first {
            let n = only.newChapters.count
            let body = n == 1 ? (only.newChapters.first?.title ?? "1 new chapter") : "\(n) new chapters"
            return (only.title, body)
        }
        let total = report.newChapterCount
        let names = report.found.prefix(3).map(\.title).joined(separator: ", ")
        let more = report.found.count > 3 ? " and \(report.found.count - 3) more" : ""
        return ("\(total) new chapters", names + more)
    }
}

/// Which works an update check leaves out, so checks stay quick and sites aren't asked
/// about works that won't change.
public struct UpdateRules: Codable, Sendable, Hashable {
    /// Works the source lists as finished.
    public var skipCompleted = false
    /// Works not opened yet.
    public var skipUnstarted = false
    /// Works with unread chapters, which the person isn't caught up on anyway.
    public var skipUnread = false

    public init(skipCompleted: Bool = false, skipUnstarted: Bool = false, skipUnread: Bool = false) {
        self.skipCompleted = skipCompleted
        self.skipUnstarted = skipUnstarted
        self.skipUnread = skipUnread
    }

    private enum CodingKeys: String, CodingKey { case skipCompleted, skipUnstarted, skipUnread }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        skipCompleted = (try? c.decode(Bool.self, forKey: .skipCompleted)) ?? false
        skipUnstarted = (try? c.decode(Bool.self, forKey: .skipUnstarted)) ?? false
        skipUnread = (try? c.decode(Bool.self, forKey: .skipUnread)) ?? false
    }

    public var isEmpty: Bool { !skipCompleted && !skipUnstarted && !skipUnread }
}

public enum UpdatePolicy {
    /// Whether the source lists the work as finished: a status like "Completed" or
    /// "Finished", or a chapter count like "20/20".
    public static func isCompleted(_ record: WorkRecord) -> Bool {
        if let status = record.work?.status?.lowercased() {
            if status.contains("incomplete") || status.contains("ongoing") || status.contains("in progress") { return false }
            let finished = ["complete", "finished", "ended", "concluded", "cancelled", "canceled", "discontinued", "hiatus ended"]
            if finished.contains(where: status.contains) { return true }
        }
        if let count = record.work?.chapterCount ?? record.summary.chapterCount {
            let parts = count.split(separator: "/").map { $0.trimmingCharacters(in: .whitespaces) }
            if parts.count == 2, let done = Int(parts[0]), let total = Int(parts[1]), total > 0 { return done >= total }
        }
        return false
    }

    /// Why a work is left out of automatic update checks, or nil when it's checked.
    /// `skippedShelves` holds the works on shelves set to skip updates.
    public static func skipReason(_ record: WorkRecord, rules: UpdateRules, skippedShelves: Set<String> = []) -> String? {
        if record.skipUpdates == true { return "Left out of update checks" }
        if skippedShelves.contains(record.key.id) { return "On a shelf left out of update checks" }
        if rules.skipCompleted, isCompleted(record) { return "Completed" }
        if rules.skipUnstarted, !record.isStarted { return "Not started" }
        if rules.skipUnread, record.hasUnread, record.isStarted { return "Has unread chapters" }
        return nil
    }

    /// The works an automatic check looks at.
    public static func targets(_ state: LibraryState, rules: UpdateRules) -> Set<WorkKey> {
        let skippedShelves = Set(state.allShelves.filter { $0.skipUpdates == true }.flatMap(\.workIDs))
        return Set(state.library.filter { skipReason($0, rules: rules, skippedShelves: skippedShelves) == nil }.map(\.key))
    }
}
