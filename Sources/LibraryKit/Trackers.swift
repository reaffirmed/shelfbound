import Foundation
import ShelfCore

/// A reading status on a tracking site. Each tracker names them differently; these are
/// the ones they all have.
public enum TrackStatus: String, Codable, Sendable, CaseIterable, Identifiable {
    case reading, planning, completed, paused, dropped, rereading
    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .reading: "Reading"
        case .planning: "Plan to read"
        case .completed: "Completed"
        case .paused: "On hold"
        case .dropped: "Dropped"
        case .rereading: "Rereading"
        }
    }
}

/// The trackers Shelfbound can link works to.
public enum TrackerKind: String, Codable, Sendable, CaseIterable, Identifiable {
    case anilist, myanimelist, mangaupdates
    public var id: String { rawValue }

    public var name: String {
        switch self {
        case .anilist: "AniList"
        case .myanimelist: "MyAnimeList"
        case .mangaupdates: "MangaUpdates"
        }
    }

    /// The tracker's ID in Tachiyomi and Mihon backups.
    public var tachiyomiSyncID: Int {
        switch self {
        case .myanimelist: 1
        case .anilist: 2
        case .mangaupdates: 7
        }
    }

    public init?(tachiyomiSyncID: Int) {
        guard let kind = Self.allCases.first(where: { $0.tachiyomiSyncID == tachiyomiSyncID }) else { return nil }
        self = kind
    }
}

/// A work's entry on a tracking site.
public struct TrackerLink: Codable, Sendable, Hashable {
    /// `TrackerKind.rawValue`, kept as a string so links from a newer version still load.
    public var tracker: String
    /// The series' ID on the tracker.
    public var remoteID: String
    public var title: String
    public var url: URL?
    public var status: TrackStatus
    /// Highest chapter read, as the tracker has it.
    public var progress: Double
    /// Chapters in the series, when the tracker knows.
    public var total: Int?
    /// 0...10, or nil when unscored.
    public var score: Double?
    public var startedAt: Date?
    public var finishedAt: Date?
    /// The tracker's ID for the person's list entry, when it has one apart from the series.
    public var entryID: String?
    public var updatedAt: Date

    public init(
        tracker: String, remoteID: String, title: String, url: URL? = nil, status: TrackStatus = .reading,
        progress: Double = 0, total: Int? = nil, score: Double? = nil, entryID: String? = nil, updatedAt: Date = Date()
    ) {
        self.tracker = tracker
        self.remoteID = remoteID
        self.title = title
        self.url = url
        self.status = status
        self.progress = progress
        self.total = total
        self.score = score
        self.entryID = entryID
        self.updatedAt = updatedAt
    }

    public var kind: TrackerKind? { TrackerKind(rawValue: tracker) }
}

public enum TrackerProgress {
    /// What to send a tracker after reading: the highest chapter number read in a row
    /// from the start, so skipping ahead to peek at chapter 80 doesn't mark 1 to 79 read.
    /// Works whose chapters have no numbers count read chapters instead.
    public static func chaptersRead(_ record: WorkRecord) -> Double {
        let order = record.readingOrder
        guard !order.isEmpty else { return 0 }
        let numbered = order.allSatisfy { $0.number != nil }
        var last: Double = 0
        var count = 0
        for chapter in order {
            guard record.isRead(chapter.id) else { break }
            count += 1
            if let n = chapter.number { last = max(last, n) }
        }
        return numbered ? floor(last) : Double(count)
    }

    /// The status to send with that progress: completed once every chapter of a finished
    /// work is read, reading once anything is, else the status as it was.
    public static func status(for record: WorkRecord, current: TrackStatus) -> TrackStatus {
        if current == .dropped || current == .paused { return current }
        let read = chaptersRead(record)
        if UpdatePolicy.isCompleted(record), !record.hasUnread, read > 0 { return .completed }
        if read > 0 && current == .planning { return .reading }
        return current
    }
}
