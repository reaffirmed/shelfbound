import Foundation
import ShelfCore

/// A filter that can require something, leave it out, or not care.
public enum TriState: String, Codable, Sendable, CaseIterable {
    case any, include, exclude

    /// Any → include → exclude → any, for a chip that cycles on tap.
    public var next: TriState {
        switch self {
        case .any: .include
        case .include: .exclude
        case .exclude: .any
        }
    }

    public func allows(_ value: Bool) -> Bool {
        switch self {
        case .any: true
        case .include: value
        case .exclude: !value
        }
    }
}

/// The library's filters, past the type tabs and shelves.
public struct LibraryFilters: Codable, Sendable, Hashable {
    public var unread: TriState = .any
    public var started: TriState = .any
    public var completed: TriState = .any
    public var downloaded: TriState = .any
    public var tracked: TriState = .any
    /// Source ID → include or exclude. With any source included, only those are shown.
    public var sources: [String: TriState] = [:]
    /// Tracker ID → include or exclude, the same way.
    public var trackers: [String: TriState] = [:]

    public init() {}

    private enum CodingKeys: String, CodingKey { case unread, started, completed, downloaded, tracked, sources, trackers }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        unread = (try? c.decode(TriState.self, forKey: .unread)) ?? .any
        started = (try? c.decode(TriState.self, forKey: .started)) ?? .any
        completed = (try? c.decode(TriState.self, forKey: .completed)) ?? .any
        downloaded = (try? c.decode(TriState.self, forKey: .downloaded)) ?? .any
        tracked = (try? c.decode(TriState.self, forKey: .tracked)) ?? .any
        sources = (try? c.decode([String: TriState].self, forKey: .sources)) ?? [:]
        trackers = (try? c.decode([String: TriState].self, forKey: .trackers)) ?? [:]
    }

    public var isEmpty: Bool { activeCount == 0 }

    /// How many filters are set, for the filter button's badge.
    public var activeCount: Int {
        [unread, started, completed, downloaded, tracked].filter { $0 != .any }.count
            + sources.values.filter { $0 != .any }.count
            + trackers.values.filter { $0 != .any }.count
    }

    /// Whether a work passes. `isDownloaded` says whether it has a chapter on the device.
    public func matches(_ record: WorkRecord, isDownloaded: Bool = false) -> Bool {
        // Each is worked out only when its filter is set: this runs for every work in the
        // library each time the library draws.
        if unread != .any, !unread.allows(record.hasUnread) { return false }
        if started != .any, !started.allows(record.isStarted) { return false }
        if completed != .any, !completed.allows(UpdatePolicy.isCompleted(record)) { return false }
        if downloaded != .any, !downloaded.allows(isDownloaded) { return false }
        if tracked != .any, !tracked.allows(record.isTracked) { return false }
        if !sources.isEmpty, !Self.passes(record.key.sourceID, sources) { return false }
        guard !trackers.isEmpty else { return true }
        let linked = Set((record.trackers ?? [:]).keys)
        let includedTrackers = trackers.filter { $0.value == .include }.map(\.key)
        if !includedTrackers.isEmpty, !includedTrackers.contains(where: linked.contains) { return false }
        if trackers.contains(where: { $0.value == .exclude && linked.contains($0.key) }) { return false }
        return true
    }

    static func passes(_ value: String, _ map: [String: TriState]) -> Bool {
        if map[value] == .exclude { return false }
        let included = map.filter { $0.value == .include }
        return included.isEmpty || included[value] != nil
    }
}
