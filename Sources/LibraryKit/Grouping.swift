import Foundation
import ShelfCore

public enum LibraryFilter: String, Codable, Sendable, CaseIterable, Identifiable {
    case all, fics, manga, manhwa
    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .all: "All"
        case .fics: "Fics"
        case .manga: "Manga"
        case .manhwa: "Manhwa"
        }
    }

    public func matches(_ format: WorkFormat) -> Bool {
        switch self {
        case .all: true
        case .fics: format.shelf == .fics
        case .manga: format.shelf == .manga
        case .manhwa: format.shelf == .manhwa
        }
    }
}

public enum LibraryGrouping: String, Codable, Sendable, CaseIterable, Identifiable {
    case fandom, format, source, none
    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .fandom: "Fandom"
        case .format: "Type"
        case .source: "Source"
        case .none: "None"
        }
    }
}

public enum LibrarySort: String, Codable, Sendable, CaseIterable, Identifiable {
    case recent, updated, title, added, latestChapter, lastFound, unreadCount, author
    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .recent: "Recently read"
        case .updated: "New chapters first"
        case .title: "Title"
        case .added: "Date added"
        case .latestChapter: "Latest chapter"
        case .lastFound: "Last update found"
        case .unreadCount: "Most unread"
        case .author: "Author"
        }
    }
}

public struct LibrarySection: Sendable, Hashable, Identifiable {
    public var title: String
    /// "2 fics, 1 manga"
    public var subtitle: String
    public var records: [WorkRecord]
    public var id: String { title }
}

public enum LibraryLayout {
    /// The fandom a work is filed under. Fics use their first fandom tag. Manga and
    /// manhwa usually have none, so a series is its own fandom, which puts a manga
    /// next to fics written about it.
    public static func fandom(of record: WorkRecord) -> String {
        if let first = record.fandoms.first, !first.isEmpty { return cleanFandom(first) }
        return record.format.isText ? "Other" : record.title
    }

    /// "Starfall Academy (Anime)" and "Starfall Academy - Rin Okaze" both file as "Starfall Academy".
    public static func cleanFandom(_ tag: String) -> String {
        var name = tag
        for separator in [" | ", " - ", " (", " – "] {
            if let range = name.range(of: separator) { name = String(name[..<range.lowerBound]) }
        }
        return name.trimmingCharacters(in: .whitespaces)
    }

    public static func sections(
        _ records: [WorkRecord], filter: LibraryFilter, grouping: LibraryGrouping, sort: LibrarySort,
        sourceName: (String) -> String = { $0 }
    ) -> [LibrarySection] {
        let visible = sorted(records.filter { $0.inLibrary && filter.matches($0.format) }, by: sort)
        func key(_ record: WorkRecord) -> String {
            switch grouping {
            case .fandom: fandom(of: record)
            case .format: record.format.label
            case .source: sourceName(record.key.sourceID)
            case .none: "All"
            }
        }
        var order: [String] = []
        var groups: [String: [WorkRecord]] = [:]
        for record in visible {
            let k = key(record)
            if groups[k] == nil { order.append(k) }
            groups[k, default: []].append(record)
        }
        // Biggest groups first, then by name; "Other" last.
        order.sort { a, b in
            if a == "Other" { return false }
            if b == "Other" { return true }
            let (ca, cb) = (groups[a]!.count, groups[b]!.count)
            return ca != cb ? ca > cb : a.localizedCaseInsensitiveCompare(b) == .orderedAscending
        }
        if grouping == .none { order = order.isEmpty ? [] : ["All"] }
        return order.map { LibrarySection(title: $0, subtitle: countLine(groups[$0]!), records: groups[$0]!) }
    }

    public static func sorted(_ records: [WorkRecord], by sort: LibrarySort) -> [WorkRecord] {
        switch sort {
        case .recent:
            return records.sorted { (a: WorkRecord, b: WorkRecord) -> Bool in
                let x: Date = a.lastReadAt ?? a.addedAt ?? .distantPast
                let y: Date = b.lastReadAt ?? b.addedAt ?? .distantPast
                return x > y
            }
        case .updated:
            return records.sorted { (a: WorkRecord, b: WorkRecord) -> Bool in
                if a.unreadNewCount != b.unreadNewCount { return a.unreadNewCount > b.unreadNewCount }
                return (a.lastReadAt ?? .distantPast) > (b.lastReadAt ?? .distantPast)
            }
        case .title:
            return records.sorted(by: titleOrder)
        case .added:
            return records.sorted { (a: WorkRecord, b: WorkRecord) -> Bool in
                (a.addedAt ?? .distantPast) > (b.addedAt ?? .distantPast)
            }
        case .latestChapter:
            // Worked out once per record, since it scans the chapter list.
            let dates: [String: Date] = Dictionary(records.map { ($0.id, $0.latestChapterDate ?? .distantPast) }, uniquingKeysWith: { a, _ in a })
            return records.sorted { (a: WorkRecord, b: WorkRecord) -> Bool in
                let x = dates[a.id] ?? .distantPast, y = dates[b.id] ?? .distantPast
                return x != y ? x > y : titleOrder(a, b)
            }
        case .lastFound:
            return records.sorted { (a: WorkRecord, b: WorkRecord) -> Bool in
                let x: Date = a.lastNewChapterAt ?? .distantPast
                let y: Date = b.lastNewChapterAt ?? .distantPast
                if x != y { return x > y }
                return (a.lastReadAt ?? .distantPast) > (b.lastReadAt ?? .distantPast)
            }
        case .unreadCount:
            let counts: [String: Int] = Dictionary(records.map { ($0.id, $0.unreadCount) }, uniquingKeysWith: { a, _ in a })
            return records.sorted { (a: WorkRecord, b: WorkRecord) -> Bool in
                let x = counts[a.id] ?? 0, y = counts[b.id] ?? 0
                return x != y ? x > y : titleOrder(a, b)
            }
        case .author:
            return records.sorted { (a: WorkRecord, b: WorkRecord) -> Bool in
                // Works without an author go last.
                let x: String = a.authors.first ?? "\u{10FFFF}"
                let y: String = b.authors.first ?? "\u{10FFFF}"
                let order = x.localizedCaseInsensitiveCompare(y)
                return order != .orderedSame ? order == .orderedAscending : titleOrder(a, b)
            }
        }
    }

    static func titleOrder(_ a: WorkRecord, _ b: WorkRecord) -> Bool {
        a.title.localizedCaseInsensitiveCompare(b.title) == .orderedAscending
    }

    /// "2 fics, 1 manga"
    public static func countLine(_ records: [WorkRecord]) -> String {
        var counts: [WorkFormat: Int] = [:]
        for r in records { counts[r.format, default: 0] += 1 }
        return WorkFormat.allCases.compactMap { format -> String? in
            guard let n = counts[format] else { return nil }
            switch format {
            case .fic: return n == 1 ? "1 fic" : "\(n) fics"
            case .novel: return n == 1 ? "1 novel" : "\(n) novels"
            case .comic: return n == 1 ? "1 comic" : "\(n) comics"
            default: return "\(n) \(format.label.lowercased())"
            }
        }.joined(separator: ", ")
    }

    /// Works with a place saved and something left to read, most recent first.
    public static func continueReading(_ records: [WorkRecord], filter: LibraryFilter = .all, limit: Int = 12) -> [WorkRecord] {
        records
            .filter { r in
                guard r.position != nil, filter.matches(r.format) else { return false }
                return r.continueChapter != nil
            }
            .sorted { ($0.lastReadAt ?? .distantPast) > ($1.lastReadAt ?? .distantPast) }
            .prefix(limit)
            .map { $0 }
    }
}

public enum ChapterOrder {
    /// Sorts by chapter number when every chapter has one (sources list them either way),
    /// and keeps one chapter per number when several translation groups posted it.
    public static func readingOrder(_ chapters: [Chapter], preferredGroup: String?) -> [Chapter] {
        readingOrder(chapters, priority: preferredGroup.map { [$0] } ?? [])
    }

    /// Chapters in reading order.
    ///
    /// - `priority`: groups in the order the person prefers them. When several groups
    ///   posted the same chapter number, the copy from the group listed first wins, then
    ///   the one the source listed first.
    /// - `hidden`: groups to leave out. A chapter is never dropped when every copy of it
    ///   is from a hidden group and nothing else covers that number, so hiding a group
    ///   can't leave gaps; and hiding every group is ignored.
    /// - `allGroups`: keeps every copy instead of one per number.
    public static func readingOrder(
        _ chapters: [Chapter], priority: [String], hidden: Set<String> = [], allGroups: Bool = false
    ) -> [Chapter] {
        var list = chapters
        if !list.isEmpty, list.allSatisfy({ $0.number != nil }) {
            list = list.enumerated().sorted { a, b in
                a.element.number! != b.element.number! ? a.element.number! < b.element.number! : a.offset < b.offset
            }.map(\.element)
        }
        guard list.contains(where: { $0.group != nil }) else { return list }

        func isHidden(_ chapter: Chapter) -> Bool { chapter.group.map(hidden.contains) ?? false }
        if !hidden.isEmpty {
            let visible = list.filter { !isHidden($0) }
            if visible.isEmpty {
                // Every chapter is from a hidden group: hiding them all would leave nothing.
            } else {
                let coveredNumbers = Set(visible.compactMap(\.number))
                list = list.filter { !isHidden($0) || ($0.number.map { !coveredNumbers.contains($0) } ?? false) }
            }
        }
        if allGroups { return list }

        var rank: [String: Int] = [:]
        for (i, group) in priority.enumerated() where rank[group] == nil { rank[group] = i }
        func score(_ chapter: Chapter) -> Int {
            if isHidden(chapter) { return Int.max }
            return chapter.group.flatMap { rank[$0] } ?? priority.count
        }
        var seen: [Double: Int] = [:]
        var out: [Chapter] = []
        for chapter in list {
            guard let number = chapter.number else {
                out.append(chapter)
                continue
            }
            if let existing = seen[number] {
                if score(chapter) < score(out[existing]) { out[existing] = chapter }
            } else {
                seen[number] = out.count
                out.append(chapter)
            }
        }
        return out
    }

    /// Groups that posted chapters of this work, most chapters first.
    public static func groups(_ chapters: [Chapter]) -> [String] {
        groupCounts(chapters).map(\.group)
    }

    /// Each group and how many chapters it posted, most first.
    public static func groupCounts(_ chapters: [Chapter]) -> [(group: String, count: Int)] {
        var counts: [String: Int] = [:]
        for c in chapters { if let g = c.group { counts[g, default: 0] += 1 } }
        return counts.sorted { $0.value != $1.value ? $0.value > $1.value : $0.key < $1.key }.map { ($0.key, $0.value) }
    }
}
