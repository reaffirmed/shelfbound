import Foundation
import ShelfCore

/// Tachiyomi and Mihon's backup (`.tachibk`): a gzipped protocol buffer. These read and
/// write the protocol buffer; the app unzips and zips it (see `Gzip`).
///
/// Field numbers follow Mihon's `Backup`, `BackupManga`, `BackupChapter`,
/// `BackupCategory`, `BackupHistory`, `BackupTracking` and `BackupSource`.
public enum TachiyomiBackup {
    // MARK: Reading

    public static func parse(_ data: Data) throws -> ImportBatch {
        let root = try ProtoMessage(data)
        let mangaList = root.messages(1)
        guard !mangaList.isEmpty || root.has(2) else { throw ImportError.unrecognised }
        var sourceNames: [Int64: String] = [:]
        for source in root.messages(101) {
            if let id = source.int(2), let name = source.string(1) { sourceNames[id] = name }
        }
        var categoryNames: [Int64: String] = [:]
        for category in root.messages(2) {
            guard let name = category.string(1) else { continue }
            categoryNames[category.int(2) ?? 0] = name
        }

        let works: [ImportedWork] = mangaList.enumerated().compactMap { index, manga in
            // Only works in the library; a backup can also hold works only browsed.
            guard manga.bool(100) ?? true, let title = manga.string(3), !title.isEmpty else { return nil }
            let sourceID = manga.int(1) ?? 0
            let chapters = manga.messages(16)
            var read = Set<Double>()
            var chapterNumberByURL: [String: Double] = [:]
            for chapter in chapters {
                let number = Double(chapter.float(9) ?? 0)
                if let url = chapter.string(1) { chapterNumberByURL[url] = number }
                if chapter.bool(4) == true, number >= 0 { read.insert(number) }
            }
            var lastRead: Date?
            for history in manga.messages(104) {
                guard let ms = history.int(2), ms > 0 else { continue }
                let date = Date(timeIntervalSince1970: TimeInterval(ms) / 1000)
                lastRead = max(lastRead ?? date, date)
            }
            let authors = [manga.string(5), manga.string(4)].compactMap { $0 }
                .flatMap { $0.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) } }
                .filter { !$0.isEmpty }
            var uniqueAuthors: [String] = []
            for a in authors where !uniqueAuthors.contains(a) { uniqueAuthors.append(a) }
            let url = manga.string(2).flatMap { $0.hasPrefix("http") ? URL(string: $0) : nil }
            let trackers: [TrackerLink] = manga.messages(18).compactMap { track in
                guard let syncID = track.int(1), let kind = TrackerKind(tachiyomiSyncID: Int(syncID)) else { return nil }
                let remote = track.int(100) ?? track.int(3) ?? 0
                guard remote > 0 else { return nil }
                var link = TrackerLink(
                    tracker: kind.rawValue, remoteID: String(remote), title: track.string(5) ?? title,
                    url: track.string(4).flatMap(URL.init(string:)),
                    status: status(fromTachiyomi: track.int(9) ?? 0, kind: kind),
                    progress: Double(track.float(6) ?? 0), total: track.int(7).flatMap { $0 > 0 ? Int($0) : nil },
                    score: track.float(8).flatMap { $0 > 0 ? Double($0) : nil })
                if let libraryID = track.int(2), libraryID > 0 { link.entryID = String(libraryID) }
                return link
            }
            let added = manga.int(13).flatMap { $0 > 0 ? Date(timeIntervalSince1970: TimeInterval($0) / 1000) : nil }
            var work = ImportedWork(
                id: "\(sourceID)|\(manga.string(2) ?? String(index))", title: title, authors: uniqueAuthors,
                sourceName: sourceNames[sourceID], url: url, readChapterNumbers: read, addedAt: added,
                lastReadAt: lastRead, categories: manga.ints(17).compactMap { categoryNames[$0] })
            work.note = manga.string(110).flatMap { $0.isEmpty ? nil : $0 }
            work.trackers = trackers
            return work
        }
        guard !works.isEmpty else { throw ImportError.empty }
        return ImportBatch(origin: .tachiyomi, works: works.sorted { $0.title < $1.title })
    }

    /// Tachiyomi keeps each tracker's own status numbers.
    static func status(fromTachiyomi value: Int64, kind: TrackerKind) -> TrackStatus {
        let table: [Int64: TrackStatus]
        switch kind {
        case .anilist: table = [1: .reading, 2: .completed, 3: .paused, 4: .dropped, 5: .planning, 6: .rereading]
        case .myanimelist: table = [1: .reading, 2: .completed, 3: .paused, 4: .dropped, 6: .planning, 7: .rereading]
        case .mangaupdates: table = [0: .reading, 1: .planning, 2: .completed, 3: .dropped, 4: .paused]
        }
        return table[value] ?? .reading
    }

    static func tachiyomiStatus(_ status: TrackStatus, kind: TrackerKind) -> Int64 {
        for candidate in Int64(0)...Int64(7) where self.status(fromTachiyomi: candidate, kind: kind) == status {
            // Each table has one number per status; the reading fallback isn't a match.
            let explicit: Bool
            switch kind {
            case .mangaupdates: explicit = candidate <= 4
            case .anilist: explicit = candidate >= 1 && candidate <= 6
            case .myanimelist: explicit = candidate >= 1 && candidate != 5 && candidate <= 7
            }
            if explicit { return candidate }
        }
        return kind == .mangaupdates ? 0 : 1
    }

    // MARK: Writing

    /// Tachiyomi's ID for a source: the first 8 bytes of MD5("name/lang/version"), as a
    /// positive 64-bit number.
    public static func sourceID(name: String, language: String, version: Int = 1) -> Int64 {
        let digest = MD5.digest(Array("\(name.lowercased())/\(language)/\(version)".utf8))
        let value = digest.prefix(8).reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
        return Int64(bitPattern: value) & Int64.max
    }

    /// The source details a backup needs: its name and language.
    public struct SourceInfo: Sendable {
        public var name: String
        public var language: String
        public init(name: String, language: String) {
            self.name = name
            self.language = language
        }
    }

    /// A backup of the library that Mihon and its forks can restore. Works keep their
    /// titles, read chapters, categories (from shelves), history, notes and tracking.
    /// Mihon links a work to a source by an ID derived from the source's name, so a work
    /// whose source has a different name there restores as a work to migrate.
    public static func export(_ state: LibraryState, source: (String) -> SourceInfo) -> Data {
        var root = ProtoWriter()
        let library = state.library.sorted { $0.title.localizedCaseInsensitiveCompare($1.title) == .orderedAscending }
        let shelves = state.allShelves
        var usedSources: [Int64: String] = [:]
        for record in library {
            let info = source(record.key.sourceID)
            let id = sourceID(name: info.name, language: info.language)
            usedSources[id] = info.name
            var manga = ProtoWriter()
            manga.int(1, id)
            manga.string(2, record.work?.url.map(\.relativePathForBackup) ?? "/" + record.key.workID)
            manga.string(3, record.title)
            manga.string(5, record.authors.joined(separator: ", "))
            manga.string(6, record.work?.summaryHTML.map(stripTags) ?? record.summary.blurb)
            manga.strings(7, record.allTags)
            manga.int(8, mihonStatus(record))
            manga.string(9, record.sourceCoverURL?.absoluteString)
            manga.int(13, record.addedAt.map { Int64($0.timeIntervalSince1970 * 1000) })
            for (order, chapter) in record.readingOrder.enumerated() {
                var c = ProtoWriter()
                c.string(1, chapter.link?.relativePathForBackup ?? chapter.id)
                c.string(2, chapter.title)
                c.string(3, chapter.group)
                c.bool(4, record.isRead(chapter.id))
                if record.position?.chapterID == chapter.id, let page = record.position?.page { c.int(6, Int64(page)) }
                c.int(8, chapter.publishedAt.map { Int64($0.timeIntervalSince1970 * 1000) })
                c.float(9, Float(chapter.number ?? ChapterMatcher.number(of: chapter) ?? -1))
                c.int(10, Int64(record.readingOrder.count - 1 - order))
                manga.message(16, c)
            }
            let shelfOrders = shelves.enumerated().filter { $0.element.contains(record.key) }.map { Int64($0.offset + 1) }
            manga.ints(17, shelfOrders)
            for link in record.trackerLinks {
                guard let kind = link.kind else { continue }
                var t = ProtoWriter()
                t.int(1, Int64(kind.tachiyomiSyncID))
                t.int(2, link.entryID.flatMap { Int64($0) })
                t.int(3, Int64(link.remoteID).flatMap { $0 <= Int64(Int32.max) ? $0 : nil })
                t.string(4, link.url?.absoluteString)
                t.string(5, link.title)
                t.float(6, Float(link.progress))
                t.int(7, link.total.map { Int64($0) })
                t.float(8, link.score.map { Float($0) })
                t.int(9, tachiyomiStatus(link.status, kind: kind))
                t.int(100, Int64(link.remoteID))
                manga.message(18, t)
            }
            if let position = record.position, let lastRead = record.lastReadAt,
               let chapter = record.chapters.first(where: { $0.id == position.chapterID }) {
                var h = ProtoWriter()
                h.string(1, chapter.link?.relativePathForBackup ?? chapter.id)
                h.int(2, Int64(lastRead.timeIntervalSince1970 * 1000))
                manga.message(104, h)
            }
            manga.string(110, record.note)
            root.message(1, manga)
        }
        for (index, shelf) in shelves.enumerated() {
            var category = ProtoWriter()
            category.string(1, shelf.name)
            category.int(2, Int64(index + 1))
            root.message(2, category)
        }
        for (id, name) in usedSources.sorted(by: { $0.key < $1.key }) {
            var s = ProtoWriter()
            s.string(1, name)
            s.int(2, id)
            root.message(101, s)
        }
        return root.data
    }

    /// Mihon's status numbers: 1 ongoing, 2 completed, 0 unknown.
    static func mihonStatus(_ record: WorkRecord) -> Int64 {
        if UpdatePolicy.isCompleted(record) { return 2 }
        let status = record.work?.status?.lowercased() ?? ""
        if status.contains("hiatus") { return 6 }
        if status.contains("ongoing") || status.contains("in progress") || status.contains("publishing") { return 1 }
        return 0
    }

    static func stripTags(_ html: String) -> String {
        html.replacingOccurrences(of: "<br ?/?>|</p>", with: "\n", options: .regularExpression)
            .replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

extension URL {
    /// Tachiyomi keeps a work's link as a path on the source's site.
    var relativePathForBackup: String {
        var path = self.path.isEmpty ? "/" : self.path
        if let query { path += "?" + query }
        return path
    }
}
