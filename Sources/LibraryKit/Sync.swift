import Foundation
import ShelfCore

extension LibraryState {
    /// Shelves and saved searches deleted here, by "shelf:<id>" or "search:<id>", so a
    /// device that still has them doesn't bring them back when libraries sync.
    public var allDeletions: [String: Date] { deletions ?? [:] }

    public mutating func recordDeletion(_ id: String, at date: Date = Date()) {
        var map = deletions ?? [:]
        map[id] = date
        deletions = map
    }
}

/// Merges two copies of a library, for keeping devices in step through a shared folder.
/// Each device writes its own copy; reading the others' merges them in. The merge never
/// loses reading: read chapters join, the latest place wins, and anything the person
/// changed wins over an older copy of it.
public enum LibrarySync {
    /// How long deletions are remembered.
    public static let deletionMemory: TimeInterval = 120 * 24 * 3600

    public static func merge(_ local: LibraryState, _ remote: LibraryState, now: Date = Date()) -> LibraryState {
        var out = local
        for (id, theirs) in remote.records {
            if let mine = local.records[id] {
                out.records[id] = merge(mine, theirs)
            } else {
                var copy = theirs
                // Covers the other device picked are files on that device.
                copy.customCover = nil
                out.records[id] = copy
            }
        }
        out.lastUpdateCheck = [local.lastUpdateCheck, remote.lastUpdateCheck].compactMap { $0 }.max()
        out.lastViewedUpdatesAt = [local.lastViewedUpdatesAt, remote.lastViewedUpdatesAt].compactMap { $0 }.max()

        var deletions = local.allDeletions.merging(remote.allDeletions) { max($0, $1) }
        deletions = deletions.filter { now.timeIntervalSince($0.value) < deletionMemory }
        out.deletions = deletions.isEmpty ? nil : deletions

        var shelves = local.allShelves
        for shelf in remote.allShelves {
            if let index = shelves.firstIndex(where: { $0.id == shelf.id }) {
                var seen = Set(shelves[index].workIDs)
                for id in shelf.workIDs where seen.insert(id).inserted { shelves[index].workIDs.append(id) }
                shelves[index].sort = shelves[index].sort ?? shelf.sort
                shelves[index].skipUpdates = shelves[index].skipUpdates ?? shelf.skipUpdates
            } else {
                shelves.append(shelf)
            }
        }
        shelves.removeAll { deletions["shelf:" + $0.id.uuidString] != nil }
        out.shelves = shelves.isEmpty && local.shelves == nil ? nil : shelves

        var searches = local.allSavedSearches
        for search in remote.allSavedSearches {
            if let index = searches.firstIndex(where: { $0.id == search.id }) {
                if (search.checkedAt ?? .distantPast) > (searches[index].checkedAt ?? .distantPast) { searches[index] = search }
            } else {
                searches.append(search)
            }
        }
        searches.removeAll { deletions["search:" + $0.id.uuidString] != nil }
        out.savedSearches = searches.isEmpty && local.savedSearches == nil ? nil : searches
        return out
    }

    /// One work, from two devices.
    public static func merge(_ mine: WorkRecord, _ theirs: WorkRecord) -> WorkRecord {
        // The person's own choices: from whichever copy changed last.
        let theirsChangedLater = (theirs.changedAt ?? .distantPast) > (mine.changedAt ?? .distantPast)
        var out = theirsChangedLater ? theirs : mine
        out.customCover = mine.customCover

        // What the source said: from whichever copy checked last.
        let fresher = (theirs.lastCheckedAt ?? .distantPast) > (mine.lastCheckedAt ?? .distantPast) ? theirs : mine
        out.work = fresher.work ?? out.work
        out.summary = fresher.summary
        out.format = fresher.format
        if !fresher.chapters.isEmpty { out.chapters = fresher.chapters }
        out.lastCheckedAt = fresher.lastCheckedAt
        out.lastNewChapterAt = [mine.lastNewChapterAt, theirs.lastNewChapterAt].compactMap { $0 }.max()

        // Reading never goes backwards.
        out.readChapterIDs = mine.readChapterIDs.union(theirs.readChapterIDs)
        out.lastReadAt = [mine.lastReadAt, theirs.lastReadAt].compactMap { $0 }.max()
        out.addedAt = [mine.addedAt, theirs.addedAt].compactMap { $0 }.min()
        switch (mine.position, theirs.position) {
        case let (a?, b?): out.position = b.updatedAt > a.updatedAt ? b : a
        case let (a, b): out.position = a ?? b
        }
        var newIDs = mine.newChapterIDs
        for id in theirs.newChapterIDs where !newIDs.contains(id) { newIDs.append(id) }
        let known = Set(out.chapters.map(\.id))
        out.newChapterIDs = newIDs.filter { !out.readChapterIDs.contains($0) && (known.isEmpty || known.contains($0)) }
        let found = (mine.newChapterFoundAt ?? [:]).merging(theirs.newChapterFoundAt ?? [:]) { min($0, $1) }
            .filter { out.newChapterIDs.contains($0.key) }
        out.newChapterFoundAt = found.isEmpty ? nil : found

        // Notes on the text: everything from both.
        out.glossary = union(mine.glossary, theirs.glossary)
        let highlights = union(mine.highlights ?? [], theirs.highlights ?? [])
        out.highlights = highlights.isEmpty && mine.highlights == nil && theirs.highlights == nil ? nil : highlights

        // Tracking: each tracker's newer entry.
        var trackers = mine.trackers ?? [:]
        for (id, link) in theirs.trackers ?? [:] where (trackers[id]?.updatedAt ?? .distantPast) < link.updatedAt {
            trackers[id] = link
        }
        if theirsChangedLater, let theirTrackers = theirs.trackers {
            // A tracker unlinked there after it changed here.
            let unlinkedAt: Date = theirs.changedAt ?? .distantPast
            trackers = trackers.filter { (id: String, link: TrackerLink) -> Bool in
                theirTrackers[id] != nil || link.updatedAt > unlinkedAt
            }
        }
        out.trackers = trackers.isEmpty ? nil : trackers
        out.changedAt = [mine.changedAt, theirs.changedAt].compactMap { $0 }.max()
        return out
    }

    static func union<T: Identifiable>(_ a: [T], _ b: [T]) -> [T] {
        var seen = Set(a.map(\.id))
        var out = a
        for item in b where seen.insert(item.id).inserted { out.append(item) }
        return out
    }
}
