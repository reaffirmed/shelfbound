import Foundation
import LibraryKit
import ShelfCore
import SourceKit
import UIKit

/// A folder the person picked in Files (often in iCloud Drive), remembered as a bookmark
/// so the app can write there again on later launches.
struct FolderBookmark: Sendable {
    let key: String

    var isSet: Bool { UserDefaults.standard.data(forKey: key) != nil }

    func resolve() -> URL? {
        guard let data = UserDefaults.standard.data(forKey: key) else { return nil }
        var stale = false
        guard let url = try? URL(resolvingBookmarkData: data, options: [], relativeTo: nil, bookmarkDataIsStale: &stale) else { return nil }
        if stale {
            let access = url.startAccessingSecurityScopedResource()
            defer { if access { url.stopAccessingSecurityScopedResource() } }
            if let fresh = try? url.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil) {
                UserDefaults.standard.set(fresh, forKey: key)
            }
        }
        return url
    }

    func save(_ url: URL) throws {
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        let data = try url.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil)
        UserDefaults.standard.set(data, forKey: key)
    }

    func clear() { UserDefaults.standard.removeObject(forKey: key) }

    var name: String? { resolve()?.lastPathComponent }

    /// Runs `body` with access to the folder. Nil when no folder is set or it's gone.
    @discardableResult
    func withAccess<T>(_ body: (URL) throws -> T) rethrows -> T? {
        guard let url = resolve() else { return nil }
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        return try body(url)
    }
}

/// Reads and writes files that iCloud Drive (or another app) may be changing at the same time.
enum CoordinatedFile {
    static func write(_ data: Data, to url: URL) throws {
        var coordinatorError: NSError?
        var writeError: Error?
        NSFileCoordinator().coordinate(writingItemAt: url, options: .forReplacing, error: &coordinatorError) { target in
            do { try data.write(to: target, options: .atomic) } catch { writeError = error }
        }
        if let error = coordinatorError ?? writeError { throw error }
    }

    /// Reading also brings down a file iCloud hasn't downloaded yet.
    static func read(_ url: URL) throws -> Data {
        var coordinatorError: NSError?
        var result: Result<Data, Error> = .failure(CocoaError(.fileReadUnknown))
        NSFileCoordinator().coordinate(readingItemAt: url, options: [], error: &coordinatorError) { target in
            result = Result { try Data(contentsOf: target) }
        }
        if let coordinatorError { throw coordinatorError }
        return try result.get()
    }

    static func delete(_ url: URL) {
        var coordinatorError: NSError?
        NSFileCoordinator().coordinate(writingItemAt: url, options: .forDeleting, error: &coordinatorError) { target in
            try? FileManager.default.removeItem(at: target)
        }
    }

    /// The files in a folder, counting ones iCloud lists as not downloaded yet
    /// (".name.icloud") under their real names.
    static func list(_ folder: URL) -> [URL] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        var seen = Set<String>()
        var out: [URL] = []
        for name in names {
            var real = name
            if name.hasPrefix("."), name.hasSuffix(".icloud") {
                real = String(name.dropFirst().dropLast(".icloud".count))
            } else if name.hasPrefix(".") {
                continue
            }
            if seen.insert(real).inserted { out.append(folder.appendingPathComponent(real)) }
        }
        return out
    }
}

/// Backups made by themselves every day or week (Settings > Backup and sync), into a
/// folder the person picked (iCloud Drive keeps them off the phone) or the app's own.
/// Only the newest few are kept.
@MainActor
enum AutoBackup {
    static let folder = FolderBookmark(key: "autoBackup.folder")
    private static let lastKey = "autoBackup.last"
    static let prefix = "Shelfbound auto-backup "

    static var lastBackup: Date? { UserDefaults.standard.object(forKey: lastKey) as? Date }

    /// Sorts the same as it reads: newest last by name.
    private static let stampFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HHmmss"
        return formatter
    }()

    /// Used when no folder is picked: inside the app, listed under Storage.
    static var localFolder: URL {
        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        return documents.appendingPathComponent("Backups", isDirectory: true)
    }

    /// A due backup is being written.
    private static var running = false

    static func runIfDue(_ model: AppModel) {
        guard !running, let interval = model.settings.autoBackup.seconds else { return }
        if let last = lastBackup, Date().timeIntervalSince(last) < interval { return }
        // The library is copied here. Making the file and writing it happen off the main
        // thread: a big library takes a moment, and iCloud Drive can be slow to answer.
        let backup = model.backupSnapshot()
        let name = prefix + stampFormatter.string(from: Date()) + ".json"
        let picked: FolderBookmark? = folder.isSet ? folder : nil
        let local = localFolder
        let keep = model.settings.keepBackups
        let namePrefix = prefix
        running = true
        Task {
            let saved = await Task.detached(priority: .utility) {
                AutoBackup.store(backup, named: name, picked: picked, local: local, keep: keep, prefix: namePrefix)
            }.value
            running = false
            if saved { UserDefaults.standard.set(Date(), forKey: lastKey) }
        }
    }

    /// Writes a backup to the picked folder, or to the app's own when that one went away
    /// (iCloud signed out, the folder deleted). True when it was saved.
    nonisolated private static func store(
        _ backup: LibraryBackup, named name: String, picked: FolderBookmark?, local: URL, keep: Int, prefix: String
    ) -> Bool {
        guard let data = try? LibraryBackup.encoder().encode(backup) else { return false }
        func save(in folder: URL) -> Bool {
            do {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                try CoordinatedFile.write(data, to: folder.appendingPathComponent(name))
                prune(in: folder, keep: keep, prefix: prefix)
                return true
            } catch {
                return false
            }
        }
        if let picked, picked.withAccess({ save(in: $0) }) == true { return true }
        return save(in: local)
    }

    /// Makes a backup now. Returns the file's name.
    @discardableResult
    static func run(_ model: AppModel) throws -> String {
        if folder.isSet {
            guard let name = try folder.withAccess({ try write(model, to: $0) }) else {
                throw CocoaError(.fileNoSuchFile, userInfo: [NSLocalizedDescriptionKey: "The backup folder can't be found. Pick it again in Settings."])
            }
            return name
        }
        return try write(model, to: nil)
    }

    private static func write(_ model: AppModel, to picked: URL?) throws -> String {
        let data = try model.makeBackup()
        let folder = picked ?? localFolder
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let name = prefix + stampFormatter.string(from: Date()) + ".json"
        try CoordinatedFile.write(data, to: folder.appendingPathComponent(name))
        prune(in: folder, keep: model.settings.keepBackups, prefix: prefix)
        UserDefaults.standard.set(Date(), forKey: lastKey)
        return name
    }

    struct File: Identifiable, Hashable {
        let url: URL
        let date: Date
        let size: Int
        var id: URL { url }
        var name: String { url.deletingPathExtension().lastPathComponent }
    }

    /// The automatic backups in the folder in use, newest first.
    static func files() -> [File] {
        func list(_ folder: URL) -> [File] {
            CoordinatedFile.list(folder)
                .filter { $0.lastPathComponent.hasPrefix(prefix) && $0.pathExtension == "json" }
                .map { url in
                    let values = try? url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
                    return File(url: url, date: values?.contentModificationDate ?? .distantPast, size: values?.fileSize ?? 0)
                }
                .sorted { $0.url.lastPathComponent > $1.url.lastPathComponent }
        }
        if folder.isSet { return folder.withAccess(list) ?? [] }
        return list(localFolder)
    }

    /// Reads a backup from the folder in use.
    static func read(_ file: File) throws -> LibraryBackup {
        let data: Data
        if folder.isSet {
            data = try folder.withAccess { _ in try CoordinatedFile.read(file.url) } ?? Data()
        } else {
            data = try CoordinatedFile.read(file.url)
        }
        return try LibraryBackup.decode(data)
    }

    static func delete(_ file: File) {
        if folder.isSet { folder.withAccess { _ in CoordinatedFile.delete(file.url) } } else { CoordinatedFile.delete(file.url) }
    }

    nonisolated private static func prune(in folder: URL, keep: Int, prefix: String) {
        let backups = CoordinatedFile.list(folder)
            .filter { $0.lastPathComponent.hasPrefix(prefix) && $0.pathExtension == "json" }
            .sorted { $0.lastPathComponent > $1.lastPathComponent }
        for old in backups.dropFirst(max(1, keep)) { CoordinatedFile.delete(old) }
    }
}

/// Keeps libraries in step across the person's devices through a folder they share (an
/// iCloud Drive folder picked on each device). Each device writes its own copy of the
/// library and reading time; syncing reads the others' and merges them in, so nothing
/// is lost when two devices change things at once.
@MainActor
@Observable
final class LibrarySyncService {
    static let shared = LibrarySyncService()

    let folder = FolderBookmark(key: "sync.folder")
    private(set) var lastSync: Date?
    private(set) var lastError: String?
    private(set) var isSyncing = false
    /// The other devices seen in the folder, with when each last wrote.
    private(set) var devices: [Device] = []
    /// Reading time from the other devices, for Reading insights.
    private(set) var otherLogs: [ReadingLog] = []
    /// Bumped when the folder changes, so views showing its name refresh.
    private(set) var folderVersion = 0

    struct Device: Identifiable, Hashable {
        let id: String
        let name: String
        let updatedAt: Date
    }

    struct Snapshot: Codable {
        var format = 1
        var device: String
        var deviceName: String
        var updatedAt: Date
        var library: LibraryState
        var readingLog: ReadingLog
    }

    static let folderName = "Shelfbound Sync"

    let deviceID: String = {
        if let id = UserDefaults.standard.string(forKey: "sync.deviceID") { return id }
        let id = UUID().uuidString
        UserDefaults.standard.set(id, forKey: "sync.deviceID")
        return id
    }()

    var isOn: Bool { folder.isSet }

    private init() {
        lastSync = UserDefaults.standard.object(forKey: "sync.last") as? Date
    }

    func setFolder(_ url: URL?) {
        if let url { try? folder.save(url) } else { folder.clear() }
        folderVersion += 1
        devices = []
        otherLogs = []
        lastError = nil
    }

    /// Reads the other devices' copies, merges them in, and writes this device's.
    func sync(_ model: AppModel) async {
        guard folder.isSet, !isSyncing else { return }
        isSyncing = true
        defer { isSyncing = false }
        let folder = folder
        let me = deviceID
        let folderName = Self.folderName
        // Read everyone else's copy off the main thread.
        let read = await Task.detached(priority: .utility) { () -> Result<[Snapshot], Error> in
            do {
                let list = try folder.withAccess { root -> [Snapshot] in
                    let dir = root.appendingPathComponent(folderName, isDirectory: true)
                    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                    let decoder = JSONDecoder()
                    decoder.dateDecodingStrategy = .iso8601
                    var found: [Snapshot] = []
                    for url in CoordinatedFile.list(dir) where url.pathExtension == "json" && url.deletingPathExtension().lastPathComponent != me {
                        guard let data = try? CoordinatedFile.read(url), let snapshot = try? decoder.decode(Snapshot.self, from: data) else { continue }
                        found.append(snapshot)
                    }
                    return found
                }
                guard let list else { return .failure(CocoaError(.fileNoSuchFile)) }
                return .success(list)
            } catch {
                return .failure(error)
            }
        }.value
        let others: [Snapshot]
        switch read {
        case let .success(list): others = list
        case let .failure(error):
            lastError = (error as? CocoaError)?.code == .fileNoSuchFile
                ? "The sync folder can't be found. Pick it again." : error.localizedDescription
            return
        }
        // Merge on the main actor, so changes made while reading aren't lost.
        var merged = model.libraryForSync()
        for snapshot in others.sorted(by: { $0.updatedAt < $1.updatedAt }) {
            merged = LibrarySync.merge(merged, snapshot.library)
        }
        model.applySynced(merged)
        let mine = Snapshot(device: me, deviceName: UIDevice.current.name, updatedAt: Date(), library: model.libraryForSync(), readingLog: model.readingLog)
        let written: Error? = await Task.detached(priority: .utility) {
            do {
                let encoder = JSONEncoder()
                encoder.dateEncodingStrategy = .iso8601
                let data = try encoder.encode(mine)
                try folder.withAccess { root in
                    let dir = root.appendingPathComponent(folderName, isDirectory: true)
                    try CoordinatedFile.write(data, to: dir.appendingPathComponent(me + ".json"))
                }
                return nil
            } catch {
                return error
            }
        }.value
        devices = others.map { Device(id: $0.device, name: $0.deviceName, updatedAt: $0.updatedAt) }.sorted { $0.updatedAt > $1.updatedAt }
        otherLogs = others.map(\.readingLog)
        lastError = written?.localizedDescription
        if written == nil {
            lastSync = Date()
            UserDefaults.standard.set(lastSync, forKey: "sync.last")
        }
    }
}

extension AppModel {
    /// Reading time on every device, for Reading insights.
    var allReadingLogs: ReadingLog {
        ReadingLog.combined([readingLog] + LibrarySyncService.shared.otherLogs)
    }

    func backUpIfDue() {
        AutoBackup.runIfDue(self)
    }

    /// Syncs with the other devices, asking iOS for time to finish if the app is leaving.
    func syncNow() {
        guard LibrarySyncService.shared.isOn else { return }
        let task = UIApplication.shared.beginBackgroundTask(withName: "Sync")
        Task {
            await LibrarySyncService.shared.sync(self)
            if task != .invalid { UIApplication.shared.endBackgroundTask(task) }
        }
    }

    /// A Tachiyomi or Mihon backup (.tachibk) of the library: works, chapters read,
    /// shelves as categories, and tracking.
    func tachiyomiBackup() throws -> Data {
        let payload = TachiyomiBackup.export(libraryForSync()) { [weak self] sourceID in
            let manifest = self?.manifest(for: sourceID)
            return TachiyomiBackup.SourceInfo(name: manifest?.name ?? sourceID, language: manifest?.languages.first ?? "en")
        }
        guard let deflated = try? (payload as NSData).compressed(using: .zlib) as Data else {
            throw CocoaError(.fileWriteUnknown)
        }
        return Gzip.wrap(deflate: deflated, original: payload)
    }

    /// The protobuf inside a Tachiyomi or Mihon backup.
    nonisolated static func unwrapTachiyomi(_ data: Data) throws -> Data {
        guard Gzip.isGzip(data) else { return data }
        let (deflate, _, _) = try Gzip.payload(of: data)
        return try (deflate as NSData).decompressed(using: .zlib) as Data
    }

    /// A work an installed source knows by this web address, for "Open in Shelfbound".
    func findWork(at url: URL) async -> WorkKey? {
        guard url.scheme == "https" || url.scheme == "http" else { return nil }
        for source in visibleSources where DomainPolicy(patterns: source.manifest.domains).allows(url) {
            guard let runtime = try? runtime(for: source.id),
                  let id = try? await runtime.workID(forURL: url) else { continue }
            return WorkKey(sourceID: source.id, workID: id)
        }
        return nil
    }

    /// Opens a work found from a web page, adding a placeholder until its page loads.
    func openFoundWork(_ key: WorkKey, title: String) {
        if record(key) == nil {
            ensureRecord(key, summary: WorkSummary(id: key.workID, title: title.isEmpty ? "Loading…" : title, authors: []))
        }
        pendingOpen = key
    }
}
