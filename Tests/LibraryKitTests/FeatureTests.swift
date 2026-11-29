import Foundation
import ShelfCore
import XCTest
@testable import LibraryKit

private func makeRecord(_ id: String, chapters: [Chapter] = [], format: WorkFormat = .manga) -> WorkRecord {
    var r = WorkRecord(key: WorkKey(sourceID: "src", workID: id), summary: WorkSummary(id: id, title: id.capitalized), format: format)
    r.inLibrary = true
    r.chapters = chapters
    return r
}

final class ChapterGroupTests: XCTestCase {
    let chapters = [
        Chapter(id: "a1", title: "1", number: 1, group: "Alpha"),
        Chapter(id: "b1", title: "1", number: 1, group: "Beta"),
        Chapter(id: "b2", title: "2", number: 2, group: "Beta"),
        Chapter(id: "c2", title: "2", number: 2, group: "Gamma"),
        Chapter(id: "c3", title: "3", number: 3, group: "Gamma"),
    ]

    func testPriorityPicksTheFirstListedGroup() {
        XCTAssertEqual(ChapterOrder.readingOrder(chapters, priority: []).map(\.id), ["a1", "b2", "c3"])
        XCTAssertEqual(ChapterOrder.readingOrder(chapters, priority: ["Gamma", "Beta"]).map(\.id), ["b1", "c2", "c3"])
        // The old single preferred group still works.
        XCTAssertEqual(ChapterOrder.readingOrder(chapters, preferredGroup: "Beta").map(\.id), ["b1", "b2", "c3"])
    }

    func testHiddenGroupsNeverLeaveGaps() {
        // Gamma alone has chapter 3, so it stays even though Gamma is hidden.
        let order = ChapterOrder.readingOrder(chapters, priority: [], hidden: ["Gamma"])
        XCTAssertEqual(order.map(\.id), ["a1", "b2", "c3"])
        let all = ChapterOrder.readingOrder(chapters, priority: [], hidden: ["Alpha", "Beta", "Gamma"])
        XCTAssertEqual(all.count, 3)
    }

    func testAllGroupsKeepsEveryCopy() {
        XCTAssertEqual(ChapterOrder.readingOrder(chapters, priority: [], allGroups: true).count, 5)
        XCTAssertEqual(ChapterOrder.groupCounts(chapters).map(\.group), ["Beta", "Gamma", "Alpha"])
    }
}

final class FilterAndPolicyTests: XCTestCase {
    func testCompletedStatus() {
        var r = makeRecord("done")
        var work = Work(id: "done", title: "Done")
        work.status = "Completed"
        r.work = work
        XCTAssertTrue(UpdatePolicy.isCompleted(r))
        r.work?.status = "Incomplete"
        XCTAssertFalse(UpdatePolicy.isCompleted(r))
        r.work?.status = nil
        r.work?.chapterCount = "20/20"
        XCTAssertTrue(UpdatePolicy.isCompleted(r))
        r.work?.chapterCount = "9/?"
        XCTAssertFalse(UpdatePolicy.isCompleted(r))
    }

    func testUpdateTargetsSkipRulesAndShelves() {
        var state = LibraryState()
        var started = makeRecord("started", chapters: [Chapter(id: "1", title: "1", number: 1)])
        started.readChapterIDs = ["1"]
        let fresh = makeRecord("fresh")
        var skipped = makeRecord("skipped")
        skipped.skipUpdates = true
        let shelved = makeRecord("shelved")
        for r in [started, fresh, skipped, shelved] { state.records[r.id] = r }
        let shelf = state.addShelf(named: "Paused")
        state.setShelf(shelf, contains: true, [shelved.key])
        state.updateShelf(shelf) { $0.skipUpdates = true }

        XCTAssertEqual(UpdatePolicy.targets(state, rules: UpdateRules()), [started.key, fresh.key])
        XCTAssertEqual(UpdatePolicy.targets(state, rules: UpdateRules(skipUnstarted: true)), [started.key])
    }

    func testTriStateFilters() {
        var a = makeRecord("a", chapters: [Chapter(id: "1", title: "1", number: 1)])
        a.trackers = ["anilist": TrackerLink(tracker: "anilist", remoteID: "5", title: "A")]
        var b = WorkRecord(key: WorkKey(sourceID: "other", workID: "b"), summary: WorkSummary(id: "b", title: "B"), format: .manga)
        b.inLibrary = true

        var filters = LibraryFilters()
        filters.unread = .include
        XCTAssertTrue(filters.matches(a))
        XCTAssertFalse(filters.matches(b))

        filters = LibraryFilters()
        filters.sources = ["other": .exclude]
        XCTAssertTrue(filters.matches(a))
        XCTAssertFalse(filters.matches(b))
        filters.sources = ["other": .include]
        XCTAssertFalse(filters.matches(a))

        filters = LibraryFilters()
        filters.tracked = .exclude
        XCTAssertFalse(filters.matches(a))
        XCTAssertTrue(filters.matches(b))
        filters = LibraryFilters()
        filters.downloaded = .include
        XCTAssertFalse(filters.matches(a))
        XCTAssertTrue(filters.matches(a, isDownloaded: true))

        filters = LibraryFilters()
        filters.trackers = ["anilist": .include]
        XCTAssertTrue(filters.matches(a))
        XCTAssertFalse(filters.matches(b))
        XCTAssertEqual(filters.activeCount, 1)
        XCTAssertEqual(TriState.any.next, .include)
    }

    func testWebtoonTags() {
        XCTAssertEqual(FormatDetector.readingMode(tags: ["Action", "Long Strip"], format: .manga), .vertical)
        XCTAssertEqual(FormatDetector.readingMode(tags: ["Manhwa"], format: .manga), .vertical)
        XCTAssertNil(FormatDetector.readingMode(tags: ["Action"], format: .manga))
        XCTAssertNil(FormatDetector.readingMode(tags: ["Webtoon"], format: .fic))
    }

    func testNewSortsAndUpdateFeedDates() {
        var a = makeRecord("a", chapters: [Chapter(id: "1", title: "1", number: 1)])
        let now = Date()
        UpdateChecker.apply([Chapter(id: "1", title: "1", number: 1), Chapter(id: "2", title: "2", number: 2)], to: &a, now: now)
        XCTAssertEqual(a.newChapterFoundAt?["2"], now)
        XCTAssertEqual(a.lastNewChapterAt, now)
        let b = makeRecord("b")
        XCTAssertEqual(LibraryLayout.sorted([b, a], by: .lastFound).map(\.key.workID), ["a", "b"])
        XCTAssertEqual(LibraryLayout.sorted([b, a], by: .unreadCount).map(\.key.workID), ["a", "b"])
        var state = LibraryState()
        state.records[a.id] = a
        state.markRead("2", in: a.key)
        XCTAssertNil(state[a.key]?.newChapterFoundAt?["2"])
    }

    func testTrackerProgressCountsReadInARow() {
        var r = makeRecord("t", chapters: (1...5).map { Chapter(id: "\($0)", title: "\($0)", number: Double($0)) })
        r.readChapterIDs = ["1", "2", "4"]
        XCTAssertEqual(TrackerProgress.chaptersRead(r), 2)
    }
}

final class BackupFormatTests: XCTestCase {
    func testMD5AndSourceIDs() {
        XCTAssertEqual(MD5.hex(""), "d41d8cd98f00b204e9800998ecf8427e")
        XCTAssertEqual(MD5.hex("The quick brown fox jumps over the lazy dog"), "9e107d9d372bb6826bd81d3542a419d6")
        // MangaDex English in Mihon.
        XCTAssertEqual(TachiyomiBackup.sourceID(name: "MangaDex", language: "en"), 2_499_283_573_021_220_255)
    }

    func testCRC32() {
        XCTAssertEqual(CRC32.checksum(Data("123456789".utf8)), 0xCBF4_3926)
    }

    func testGzipFraming() throws {
        let payload = Data([1, 2, 3])
        let wrapped = Gzip.wrap(deflate: payload, original: Data("abc".utf8))
        XCTAssertTrue(Gzip.isGzip(wrapped + Data(repeating: 0, count: 8)) || wrapped.count == 21)
        let parsed = try Gzip.payload(of: wrapped)
        XCTAssertEqual(parsed.deflate, payload)
        XCTAssertEqual(parsed.size, 3)
    }

    func testRoundTripThroughTachiyomiBackup() throws {
        var state = LibraryState()
        var r = makeRecord("hollow", chapters: (1...3).map { Chapter(id: "c\($0)", title: "Chapter \($0)", number: Double($0), group: "Team") })
        r.readChapterIDs = ["c1", "c2"]
        r.note = "Reread arc 2"
        r.addedAt = Date(timeIntervalSince1970: 1_700_000_000)
        r.summary.authors = ["Mara Venn"]
        r.trackers = ["anilist": TrackerLink(tracker: "anilist", remoteID: "1234", title: "Hollow", status: .reading, progress: 2)]
        state.records[r.id] = r
        let shelf = state.addShelf(named: "Favourites")
        state.setShelf(shelf, contains: true, [r.key])

        let data = TachiyomiBackup.export(state) { _ in .init(name: "Example", language: "en") }
        let batch = try TachiyomiBackup.parse(data)
        XCTAssertEqual(batch.origin, .tachiyomi)
        XCTAssertEqual(batch.works.count, 1)
        let work = try XCTUnwrap(batch.works.first)
        XCTAssertEqual(work.title, "Hollow")
        XCTAssertEqual(work.authors, ["Mara Venn"])
        XCTAssertEqual(work.sourceName, "Example")
        XCTAssertEqual(work.readChapterNumbers, [1, 2])
        XCTAssertEqual(work.categories, ["Favourites"])
        XCTAssertEqual(work.note, "Reread arc 2")
        XCTAssertEqual(work.addedAt, r.addedAt)
        XCTAssertEqual(work.trackers.first?.remoteID, "1234")
        XCTAssertEqual(work.trackers.first?.status, .reading)
    }

    func testProtobufPackedAndUnknownFields() throws {
        // Field 17 packed [1, 300], an unknown fixed64 field 50, and a string field 3.
        var bytes: [UInt8] = [0x8A, 0x01, 0x03, 0x01, 0xAC, 0x02]
        bytes += [0x91, 0x03] + [UInt8](repeating: 7, count: 8)
        bytes += [0x1A, 0x02, 0x68, 0x69]
        let message = try ProtoMessage(bytes: bytes)
        XCTAssertEqual(message.ints(17), [1, 300])
        XCTAssertEqual(message.string(3), "hi")
        XCTAssertThrowsError(try ProtoMessage(bytes: [0x1A, 0x05, 0x68]))
    }
}

final class SyncTests: XCTestCase {
    func testMergeKeepsAllReadingAndLatestPlace() {
        var phone = makeRecord("w", chapters: (1...3).map { Chapter(id: "c\($0)", title: "\($0)", number: Double($0)) })
        var tablet = phone
        phone.readChapterIDs = ["c1"]
        tablet.readChapterIDs = ["c2"]
        phone.position = ReadingPosition(chapterID: "c1", chapterTitle: "1", progress: 0.5, updatedAt: Date(timeIntervalSince1970: 10))
        tablet.position = ReadingPosition(chapterID: "c2", chapterTitle: "2", progress: 0.2, updatedAt: Date(timeIntervalSince1970: 20))
        tablet.note = "from tablet"
        tablet.changedAt = Date(timeIntervalSince1970: 30)
        phone.customCover = "mine.jpg"
        let merged = LibrarySync.merge(phone, tablet)
        XCTAssertEqual(merged.readChapterIDs, ["c1", "c2"])
        XCTAssertEqual(merged.position?.chapterID, "c2")
        XCTAssertEqual(merged.note, "from tablet")
        XCTAssertEqual(merged.customCover, "mine.jpg")
    }

    func testDeletedShelvesStayDeleted() {
        var a = LibraryState()
        let id = a.addShelf(named: "Old")
        var b = a
        a.removeShelf(id)
        let merged = LibrarySync.merge(a, b)
        XCTAssertTrue(merged.allShelves.isEmpty)
        b.shelves = b.allShelves + [CustomShelf(name: "New")]
        XCTAssertEqual(LibrarySync.merge(a, b).allShelves.map(\.name), ["New"])
    }

    func testReadingInsights() {
        var log = ReadingLog()
        let calendar = Calendar(identifier: .gregorian)
        let now = Date(timeIntervalSince1970: 1_750_000_000)
        let key = WorkKey(sourceID: "s", workID: "w")
        for offset in 0..<3 {
            let day = calendar.date(byAdding: .day, value: -offset, to: now)!
            log.addTime(300, work: key, at: day)
            log.addChapter(words: 1000, at: day)
        }
        let insights = ReadingInsights(log, now: now, calendar: calendar)
        XCTAssertEqual(insights.currentStreak, 3)
        XCTAssertEqual(insights.week.chapters, 3)
        XCTAssertEqual(insights.today.seconds, 300)
        XCTAssertEqual(insights.topWorks.first?.id, key.id)
        XCTAssertEqual(insights.lastThirtyDays.count, 30)
        XCTAssertEqual(ReadingLog.combined([log, log]).days.values.reduce(0) { $0 + $1.chapters }, 6)
    }
}

final class SiteProgressTests: XCTestCase {
    func testServerProgressMarksReadAndSetsPlace() {
        var one = Chapter(id: "1", title: "Chapter 1", number: 1)
        one.read = true
        var two = Chapter(id: "2", title: "Chapter 2", number: 2)
        two.lastPage = 7
        let three = Chapter(id: "3", title: "Chapter 3", number: 3)
        var r = makeRecord("w", chapters: [one, two, three])
        r.newChapterIDs = ["1", "3"]

        XCTAssertTrue(UpdateChecker.applySiteProgress(to: &r))
        XCTAssertEqual(r.readChapterIDs, ["1"])
        XCTAssertEqual(r.newChapterIDs, ["3"])
        XCTAssertEqual(r.position?.chapterID, "2")
        XCTAssertEqual(r.position?.page, 7)
        // Nothing new the second time.
        XCTAssertFalse(UpdateChecker.applySiteProgress(to: &r))
    }

    func testMarkingUnreadForgetsTheServersOldMark() {
        var one = Chapter(id: "1", title: "Chapter 1", number: 1)
        one.read = true
        var state = LibraryState()
        var r = makeRecord("w", chapters: [one, Chapter(id: "2", title: "Chapter 2", number: 2)])
        UpdateChecker.applySiteProgress(to: &r)
        state.records[r.id] = r
        XCTAssertTrue(state.markRead("1", in: r.key, false))
        // A check that couldn't reach the server runs on the saved list: it stays unread.
        state.update(r.key) { record in _ = UpdateChecker.applySiteProgress(to: &record) }
        XCTAssertEqual(state[r.key]?.readChapterIDs, [])
    }

    func testUnreadCountsFollowGroups() {
        // Two groups posted chapter 1: reading one copy leaves nothing unread.
        var r = makeRecord("g", chapters: [
            Chapter(id: "a1", title: "1", number: 1, group: "Alpha"),
            Chapter(id: "b1", title: "1", number: 1, group: "Beta"),
        ])
        XCTAssertTrue(r.hasUnread)
        XCTAssertEqual(r.unreadCount, 1)
        r.readChapterIDs = ["a1"]
        XCTAssertFalse(r.hasUnread)
        XCTAssertEqual(r.unreadCount, 0)
        // Without groups every chapter counts.
        var plain = makeRecord("p", chapters: [Chapter(id: "1", title: "1", number: 1), Chapter(id: "2", title: "2", number: 2)])
        plain.readChapterIDs = ["1"]
        XCTAssertTrue(plain.hasUnread)
        XCTAssertEqual(plain.unreadCount, 1)
    }

    func testServerProgressKeepsAPlaceInAnUnreadChapter() {
        var two = Chapter(id: "2", title: "Chapter 2", number: 2)
        two.lastPage = 3
        var r = makeRecord("w", chapters: [Chapter(id: "1", title: "Chapter 1", number: 1), two])
        r.position = ReadingPosition(chapterID: "1", chapterTitle: "Chapter 1", progress: 0.4)
        XCTAssertFalse(UpdateChecker.applySiteProgress(to: &r))
        XCTAssertEqual(r.position?.chapterID, "1")
    }
}
