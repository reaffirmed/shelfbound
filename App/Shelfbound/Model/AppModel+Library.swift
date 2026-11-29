import DownloadKit
import Foundation
import LibraryKit
import ShelfCore

// Library actions used by the newer screens: chapter selections, storage, random picks.
extension AppModel {
    /// Deletes the downloads of chapters already read, across the library.
    func deleteReadDownloads() {
        var refs: [ChapterRef] = []
        for record in library.records.values {
            for id in record.readChapterIDs {
                let ref = ChapterRef(work: record.key, chapterID: id)
                if downloads.isDownloaded(ref) { refs.append(ref) }
            }
        }
        guard !refs.isEmpty else { return }
        let manager = downloadManager
        Task { for ref in refs { await manager.delete(ref) } }
    }

    /// Deletes these chapters' downloads, for selections in the chapter list.
    func deleteDownloads(_ chapterIDs: [String], in key: WorkKey) {
        let refs = chapterIDs.map { ChapterRef(work: key, chapterID: $0) }.filter { downloads.isDownloaded($0) }
        guard !refs.isEmpty else { return }
        let manager = downloadManager
        Task { for ref in refs { await manager.delete(ref) } }
    }

    /// Puts failed chapter downloads back in the queue.
    @discardableResult
    func retryFailedDownloads() async -> Int {
        await downloadManager.retryAllFailed()
    }

    /// A work to read next, picked at random from `records`: one with chapters left to
    /// read when there is one, else any.
    func randomPick(from records: [WorkRecord]) -> WorkRecord? {
        records.filter(\.hasUnread).randomElement() ?? records.randomElement()
    }
}
