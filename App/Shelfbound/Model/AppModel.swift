import DownloadKit
import Foundation
import LibraryKit
import Observation
import RepoKit
import ShelfCore
import SourceKit
import UIKit

struct RepoLink: Identifiable {
    let url: String
    var id: String { url }
}

struct SavedRepo: Codable, Hashable, Identifiable {
    var url: URL
    var name: String
    var maintainer: String?
    var publicKey: String
    var sourceCount: Int?
    var checkedAt: Date?
    var id: URL { url }
}

/// A screen a link or a notification asks for, shown over whatever tab is open.
enum AppScreen: String, Identifiable {
    case updates, downloads, insights, storage
    var id: String { rawValue }
}

/// A search a link asked for.
struct PendingSearch: Equatable {
    var query: String
    var sourceID: String?
}

/// A web page to open in the in-app browser.
struct BrowserLink: Identifiable, Equatable {
    let url: URL
    /// Sent with the first request, for image hosts that want to know the page asking.
    var headers: [String: String]? = nil
    var id: URL { url }
}

/// A chapter link that no installed source can read.
struct UnhandledLink: Error, LocalizedError {
    let url: URL
    var errorDescription: String? { "No installed source reads \(url.host ?? "this site"). Open it in the browser or use reader mode." }
}

/// The app's state: repos and sources, the library, settings and downloads.
@MainActor
@Observable
final class AppModel {
    static let shared = AppModel()
    nonisolated static let appVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0.7.1"

    private(set) var repos: [SavedRepo] = []
    private(set) var installed: [InstalledSource] = []
    /// Updates available for installed sources, by source ID, from the last repo check.
    private(set) var sourceUpdates: [String: (entry: RepoEntry, index: RepoIndex, repo: URL)] = [:]
    private(set) var library = LibraryState()
    var settings = AppSettings() {
        didSet { settingsChanged(from: oldValue) }
    }
    private(set) var downloads = DownloadSnapshot()
    private(set) var isCheckingUpdates = false
    private(set) var lastReport: UpdateReport?
    private(set) var isCheckingSavedSearches = false
    /// Goes up each time the person passes a site's bot check, so screens showing that
    /// error can try again.
    private(set) var verifiedCount = 0

    var lastError: String?
    var showingError = false
    var pendingRepoLink: RepoLink?
    /// Set by a notification tap; the library opens this work.
    var pendingOpen: WorkKey?
    /// The tab or sidebar item showing, so menu commands and Siri can switch it.
    var selectedTab: AppTab = .library
    /// A work to open straight into the reader at its place, from Siri or Shortcuts.
    var pendingContinue: WorkKey?
    /// A tapped "downloads paused" notification: show the Downloads screen.
    var pendingShowDownloads = false
    /// The chapter `pendingContinue` should open at, from a `shelfbound://read` link.
    var pendingChapter: String?
    /// A screen a link asked for (updates, downloads, insights).
    var pendingScreen: AppScreen?
    /// A search a link asked for.
    var pendingSearch: PendingSearch?
    /// A site a link asked to open in the in-app browser.
    var pendingBrowse: BrowserLink?
    /// What self-hosted server sources were told (address, user name), by source ID and
    /// field. Secrets are in the Keychain, not here.
    private(set) var serverValues: [String: [String: String]] = [:]
    /// Reading time by day on this device, for Reading insights.
    private(set) var readingLog = ReadingLog()
    /// The app lock is showing.
    var isLocked = false
    /// A Tachiyomi or Mihon backup opened from Files, for the import screen.
    var pendingImportFile: URL?
    /// AniList, MyAnimeList and MangaUpdates.
    @ObservationIgnored let trackers = TrackerService()
    /// Places read in incognito: the reader keeps its place while it's open, but none of
    /// it reaches the library or history.
    @ObservationIgnored private var incognitoPositions: [WorkKey: ReadingPosition] = [:]
    /// The page last sent to a server that keeps reading progress, per chapter.
    @ObservationIgnored private var pushedPages: [String: Int] = [:]
    /// Whether each server secret is saved, by "source/field". See `hasSecret`.
    @ObservationIgnored private var knownSecrets: [String: Bool] = [:]
    @ObservationIgnored private var readingLogSave: Task<Void, Never>?
    /// When the app last went to the background, for the app lock's delay.
    @ObservationIgnored var backgroundedAt: Date?
    /// Sites the person signed in to, by source ID. The cookies are in the Keychain.
    private(set) var accounts: [String: SavedAccount] = [:]

    /// Signed-in sources' cookies. Each source's go only with its own requests.
    @ObservationIgnored let accountJars = AccountCookieJars()
    @ObservationIgnored let network: URLSessionNetwork
    @ObservationIgnored let networkMonitor: NetworkMonitor
    @ObservationIgnored let transfer: BackgroundTransfer
    @ObservationIgnored let downloadManager: DownloadManager
    @ObservationIgnored private let store: SourceStore?
    @ObservationIgnored private let client = RepoClient(appVersion: AppModel.appVersion)
    @ObservationIgnored private var runtimes: [String: SourceRuntime] = [:]
    /// First pages of browse lists, so switching tabs doesn't refetch them (AO3 asks for
    /// three seconds between requests). Keyed by "sourceID/listingID".
    @ObservationIgnored private var listingCache: [String: (at: Date, page: SearchPage)] = [:]
    @ObservationIgnored private let defaults = UserDefaults.standard
    @ObservationIgnored private let libraryFile: LibraryFile?
    @ObservationIgnored private var saveTask: Task<Void, Never>?
    /// Where each open reader is right now. Readers report their place several times a
    /// second; putting each report straight into `library` redrew every screen that shows
    /// the library, so they wait here and go in together (see `flushPositions`).
    @ObservationIgnored private var livePositions: [WorkKey: ReadingPosition] = [:]
    @ObservationIgnored private var lastPositionFlush = Date.distantPast
    /// Writes the library file one save at a time, off the main thread.
    @ObservationIgnored private let saveQueue = DispatchQueue(label: "app.shelfbound.library-save", qos: .utility)
    @ObservationIgnored private let resolverBox: ResolverBox
    @ObservationIgnored private let widgets = WidgetBridge()
    /// EPUB, PDF, CBZ and CBR files the person imported.
    @ObservationIgnored let localFiles: LocalFiles?
    /// Files being imported right now, for the progress banner.
    private(set) var importingFiles: [String] = []

    private enum Keys {
        static let repos = "repos"
        static let settings = "settings"
        static let accounts = "accounts"
        static let signedOutAccounts = "accounts.signedOut"
        static let servers = "servers"
        static let lastTab = "lastTab"
    }

    private init() {
        store = try? SourceStore()
        libraryFile = try? LibraryFile.default()
        localFiles = try? LocalFiles.default()
        let layout = (try? DownloadLayout.default())
            ?? DownloadLayout(root: FileManager.default.temporaryDirectory.appendingPathComponent("Downloads"))
        // Page downloads from a self-hosted server get its key the way the readers' images do.
        let transfer = BackgroundTransfer(staging: layout.staging, prepare: { request in
            ImageLoader.shared.addHostHeaders(to: &request)
        })
        let monitor = NetworkMonitor()
        let box = ResolverBox()
        let loadedSettings = Self.load(AppSettings.self, Keys.settings, from: .standard) ?? AppSettings()
        network = URLSessionNetwork(
            clearances: .shared, accounts: accountJars,
            browserFetch: { request in
                // The browser shares its cookies with the sign-in page, so a site someone is
                // signed in to never goes through it: that sign-in stays with its own source.
                if let url = request.url, await AppModel.signedInSiteCovers(url) { return nil }
                return try await BrowserFetcher.hostResponse(for: request)
            })
        self.transfer = transfer
        self.networkMonitor = monitor
        self.resolverBox = box
        downloadManager = DownloadManager(
            layout: layout, resolver: box, transfer: transfer, network: monitor,
            settings: loadedSettings.downloads)

        settings = loadedSettings
        repos = Self.load([SavedRepo].self, Keys.repos, from: .standard) ?? []
        installed = store?.installed() ?? []
        library = libraryFile?.load() ?? LibraryState()
        relinkLocalCovers()
        accounts = Self.load([String: SavedAccount].self, Keys.accounts, from: .standard) ?? [:]
        serverValues = Self.load([String: [String: String]].self, Keys.servers, from: .standard) ?? [:]
        readingLog = Self.loadReadingLog()
        // The tab the app opens on.
        if let start = loadedSettings.startTab.tab {
            selectedTab = loadedSettings.visibleTabs.contains(start) ? start : loadedSettings.visibleTabs.first ?? .library
        } else if let key = UserDefaults.standard.string(forKey: Keys.lastTab), let last = AppTab(key: key),
                  loadedSettings.visibleTabs.contains(last) {
            selectedTab = last
        }
        isLocked = loadedSettings.appLock
        // Each signed-in source gets its own cookie jar, filled from the Keychain. Apps
        // before 0.5.6 put sign-in cookies in the shared store, where every source, reader
        // mode and image request could send them, so take them out of there.
        for sourceID in accounts.keys {
            let saved = AccountKeychain.load(for: sourceID)
            accountJars.set(saved, for: sourceID)
            Self.removeSharedCookies(named: Set(saved.map(\.name)), like: saved)
        }
        accountJars.onChange { sourceID, cookies in
            // The site refreshed its session cookie: keep the saved copy current.
            Task { @MainActor in
                guard AppModel.shared.accounts[sourceID] != nil, !cookies.isEmpty else { return }
                AccountKeychain.save(cookies, for: sourceID)
            }
        }
        resolverBox.model = self
        ImageLoader.shared.screenScale = UIScreen.main.scale

        let manager = downloadManager
        networkMonitor.onChange = { _ in Task { await manager.networkChanged() } }
        Task {
            _ = await manager.observe { snapshot in
                Task { @MainActor in AppModel.shared.downloadsChanged(snapshot) }
            }
            await manager.start()
        }
        configureRateLimits()
        for source in installed { registerImageHeaders(for: source.id) }
    }

    // MARK: - Repos

    func handle(url: URL) {
        // A file opened with "Open in Shelfbound" or shared from Files.
        if url.isFileURL {
            if url.pathExtension.lowercased() == "tachibk" || url.pathExtension.lowercased() == "proto" {
                pendingImportFile = url
            } else {
                Task { await importFiles([url]) }
            }
            return
        }
        // Tracker sign-ins come back as shelfbound://anilist#access_token=… and the like.
        if url.scheme == DeepLink.scheme, TrackerService.handles(url) {
            Task { await trackers.finishSignIn(url) }
            return
        }
        // Widgets' links, from before deep links had their own parser.
        if let key = WidgetSnapshot.workKey(from: url) {
            pendingOpen = key
            return
        }
        guard let link = DeepLink.parse(url) else { return }
        open(link)
    }

    /// Goes where a `shelfbound://` link points.
    func open(_ link: DeepLink) {
        switch link {
        case let .addRepo(target):
            pendingRepoLink = RepoLink(url: target)
        case let .open(key):
            pendingOpen = key
        case let .read(key, chapterID):
            pendingChapter = chapterID
            pendingContinue = key
        case let .search(query, sourceID):
            selectedTab = .search
            pendingSearch = PendingSearch(query: query, sourceID: sourceID)
        case let .tab(tab):
            selectedTab = AppTab(tab)
        case .updates:
            pendingScreen = .updates
        case .downloads:
            pendingScreen = .downloads
        case .insights:
            pendingScreen = .insights
        case let .browse(url):
            pendingBrowse = BrowserLink(url: url)
        }
    }

    /// The tab showing changed: remember it for "open on the last tab used".
    func tabChanged(_ tab: AppTab) {
        defaults.set(tab.key, forKey: Keys.lastTab)
    }

    func fetchIndex(for input: String) async throws -> (URL, RepoIndex) {
        guard let url = RepoClient.indexURL(for: input) else { throw URLError(.badURL) }
        return (url, try await client.fetchIndex(url))
    }

    func addRepo(url: URL, index: RepoIndex) {
        repos.removeAll { $0.url == url }
        repos.append(SavedRepo(url: url, name: index.name, maintainer: index.maintainer, publicKey: index.publicKey,
                               sourceCount: index.sources.count, checkedAt: Date()))
        save(repos, as: Keys.repos)
    }

    func removeRepo(_ repo: SavedRepo) {
        repos.removeAll { $0.url == repo.url }
        client.pins.removePin(for: repo.url)
        save(repos, as: Keys.repos)
    }

    /// Refreshes every repo's index and notes which installed sources have updates.
    func refreshRepos() async {
        for repo in repos {
            guard let index = try? await client.fetchIndex(repo.url) else { continue }
            if let i = repos.firstIndex(where: { $0.url == repo.url }) {
                repos[i].sourceCount = index.sources.count
                repos[i].checkedAt = Date()
            }
            for entry in store?.updates(in: index, repo: repo.url) ?? [] {
                sourceUpdates[entry.id] = (entry, index, repo.url)
            }
        }
        save(repos, as: Keys.repos)
    }

    // MARK: - Sources

    func install(_ entry: RepoEntry, index: RepoIndex, repo: URL) async {
        do {
            let (package, data) = try await client.downloadPackage(entry, index: index, indexURL: repo)
            try store?.install(package, data: data, from: repo)
            runtimes[entry.id]?.close()
            runtimes[entry.id] = nil
            forgetListings(of: entry.id)
            sourceUpdates[entry.id] = nil
            installed = store?.installed() ?? []
            configureRateLimits()
            registerImageHeaders(for: entry.id)
        } catch {
            report(error)
        }
    }

    func updateSource(_ id: String) async {
        guard let update = sourceUpdates[id] else { return }
        await install(update.entry, index: update.index, repo: update.repo)
    }

    func uninstall(_ id: String) {
        runtimes[id]?.close()
        runtimes[id] = nil
        forgetListings(of: id)
        // A server source's key stops going out with images. Its address and key stay
        // saved, as sign-ins do, so installing it again picks up where it was.
        if let address = serverAddress(for: id) { ImageLoader.shared.setHeaders(nil, forServer: address) }
        try? store?.remove(id)
        installed = store?.installed() ?? []
        settings.pinnedSources.removeAll { $0 == id }
    }

    /// Installs every source update the last repo check found.
    func updateAllSources() async {
        for id in sourceUpdates.keys.sorted() { await updateSource(id) }
    }

    // MARK: - Pinned sources

    func isPinned(_ sourceID: String) -> Bool { settings.pinnedSources.contains(sourceID) }

    func togglePin(_ sourceID: String) {
        if isPinned(sourceID) {
            settings.pinnedSources.removeAll { $0 == sourceID }
        } else {
            settings.pinnedSources.append(sourceID)
        }
    }

    /// Pinned sources first, in the person's order, then the rest as they were.
    func pinnedFirst(_ sources: [InstalledSource]) -> [InstalledSource] {
        guard !settings.pinnedSources.isEmpty else { return sources }
        // Settings from a backup or another device can repeat an ID; the first place counts.
        let order = Dictionary(settings.pinnedSources.enumerated().map { ($1, $0) }, uniquingKeysWith: { first, _ in first })
        return sources.enumerated().sorted { a, b in
            switch (order[a.element.id], order[b.element.id]) {
            case let (x?, y?): x < y
            case (_?, nil): true
            case (nil, _?): false
            case (nil, nil): a.offset < b.offset
            }
        }.map(\.element)
    }

    func isInstalled(_ entry: RepoEntry) -> InstalledSource? {
        installed.first { $0.id == entry.id }
    }

    func manifest(for sourceID: String) -> SourceManifest? {
        installed.first { $0.id == sourceID }?.manifest
    }

    func sourceName(_ sourceID: String) -> String {
        if sourceID == LocalBooks.sourceID { return LocalBooks.sourceName }
        return manifest(for: sourceID)?.name ?? sourceID
    }

    func runtime(for sourceID: String) throws -> SourceRuntime {
        if let runtime = runtimes[sourceID] { return runtime }
        guard let store else { throw SourceError.unavailable }
        let package = try store.package(for: sourceID)
        let runtime = try SourceRuntime(
            package: package, network: network,
            settings: runtimeSettings(for: sourceID), extraDomains: serverDomains(for: package.manifest))
        runtimes[sourceID] = runtime
        return runtime
    }

    private func runtimeSettings(for sourceID: String) -> [String: String] {
        var values = ["maxRating": settings.maxRating.rawValue]
        if let account = accounts[sourceID] { values["account"] = account.username }
        if let server = manifest(for: sourceID)?.server {
            for field in server.fields {
                let raw = field.type == .secret ? SecretStore.load(field.id, for: sourceID) : serverValues[sourceID]?[field.id]
                guard let raw, !raw.isEmpty else { continue }
                values[field.id] = field.type == .url ? ServerConfig.normalized(raw) : raw
            }
        }
        return values
    }

    /// The host of a self-hosted server's address, which its source may reach.
    private func serverDomains(for manifest: SourceManifest) -> [String] {
        guard let field = manifest.server?.addressField,
              let address = serverValues[manifest.id]?[field.id], let host = ServerConfig.host(of: address) else { return [] }
        return [host]
    }

    // MARK: - Self-hosted servers

    /// What the person typed for a server source's field. Secrets read back as empty.
    func serverValue(_ fieldID: String, for sourceID: String) -> String {
        serverValues[sourceID]?[fieldID] ?? ""
    }

    func hasSecret(_ fieldID: String, for sourceID: String) -> Bool {
        // Remembered, since source rows ask on every draw and the Keychain is slow to answer.
        let id = sourceID + "/" + fieldID
        if let known = knownSecrets[id] { return known }
        let has = SecretStore.load(fieldID, for: sourceID)?.isEmpty == false
        knownSecrets[id] = has
        return has
    }

    /// Whether every required field of a server source is filled in.
    func isServerConfigured(_ sourceID: String) -> Bool {
        guard let server = manifest(for: sourceID)?.server else { return true }
        return server.fields.allSatisfy { field in
            guard field.required ?? (field.type == .url) else { return true }
            return field.type == .secret ? hasSecret(field.id, for: sourceID) : !serverValue(field.id, for: sourceID).isEmpty
        }
    }

    /// Saves a server source's fields and starts it again. `secrets` left empty keep the saved one.
    func saveServer(_ sourceID: String, values: [String: String], secrets: [String: String]) {
        // The key stops going to the old address when the address changes.
        if let old = serverAddress(for: sourceID) { ImageLoader.shared.setHeaders(nil, forServer: old) }
        var stored = serverValues[sourceID] ?? [:]
        for (id, value) in values { stored[id] = value.trimmingCharacters(in: .whitespacesAndNewlines) }
        serverValues[sourceID] = stored
        for (id, secret) in secrets where !secret.isEmpty { SecretStore.save(secret, id, for: sourceID) }
        knownSecrets = knownSecrets.filter { !$0.key.hasPrefix(sourceID + "/") }
        save(serverValues, as: Keys.servers)
        restartRuntime(sourceID)
        registerImageHeaders(for: sourceID)
    }

    /// Lets covers and pages from a server source's own address carry its key.
    private func registerImageHeaders(for sourceID: String) {
        guard let address = serverAddress(for: sourceID), let server = manifest(for: sourceID)?.server else { return }
        let values = runtimeSettings(for: sourceID)
        ImageLoader.shared.setHeaders(server.filledImageHeaders(values), query: server.filledImageQuery(values), forServer: address)
    }

    /// The server's address as a link, from what the person typed.
    private func serverAddress(for sourceID: String) -> URL? {
        guard let field = manifest(for: sourceID)?.server?.addressField,
              let typed = serverValues[sourceID]?[field.id], ServerConfig.host(of: typed) != nil else { return nil }
        return URL(string: ServerConfig.normalized(typed))
    }

    func forgetServer(_ sourceID: String) {
        if let address = serverAddress(for: sourceID) { ImageLoader.shared.setHeaders(nil, forServer: address) }
        serverValues[sourceID] = nil
        if let server = manifest(for: sourceID)?.server {
            for field in server.fields where field.type == .secret { SecretStore.delete(field.id, for: sourceID) }
        }
        knownSecrets = knownSecrets.filter { !$0.key.hasPrefix(sourceID + "/") }
        save(serverValues, as: Keys.servers)
        restartRuntime(sourceID)
    }

    /// Asks the server whether the saved address and key work.
    func checkServer(_ sourceID: String) async throws -> String {
        restartRuntime(sourceID)
        let runtime = try runtime(for: sourceID)
        if let line = try await runtime.checkServer() { return line }
        _ = try await runtime.search(query: "", page: 1)
        return "Connected."
    }

    /// Starts the source again, so it sees changed settings such as who is signed in.
    private func restartRuntime(_ sourceID: String) {
        runtimes[sourceID]?.close()
        runtimes[sourceID] = nil
        forgetListings(of: sourceID)
    }

    // MARK: - Accounts

    /// Installed sources the person can sign in to.
    var accountSources: [InstalledSource] {
        visibleSources.filter { $0.manifest.has(.account) && $0.manifest.account != nil }
    }

    func isSignedIn(_ sourceID: String) -> Bool { accounts[sourceID] != nil }

    /// Whether `url` is on a site that a signed-in source reads.
    static func signedInSiteCovers(_ url: URL) -> Bool {
        let model = AppModel.shared
        return model.accounts.keys.contains { sourceID in
            model.manifest(for: sourceID).map { DomainPolicy(patterns: $0.domains).allows(url) } ?? false
        }
    }

    var signedInSourceIDs: [String] { Array(accounts.keys) }

    /// Called with the cookies from the sign-in web view. Asks the source who is signed in,
    /// and keeps the cookies in the Keychain if somebody is. Returns the account, or nil
    /// when the site doesn't show anyone signed in yet.
    func finishSignIn(sourceID: String, cookies: [HTTPCookie]) async throws -> SourceAccount? {
        guard let manifest = manifest(for: sourceID) else { throw SourceError.unavailable }
        // The site's own cookies only, minus a Cloudflare pass, which the shared store keeps.
        let siteCookies = AccountKeychain.cookies(cookies, matching: manifest.domains).filter { $0.name != "cf_clearance" }
        let hadAccount = accounts[sourceID] != nil
        accountJars.set(siteCookies, for: sourceID)
        restartRuntime(sourceID)
        guard let account = try await runtime(for: sourceID).getAccount() else {
            // Nobody signed in: go back to what was there before.
            accountJars.set(hadAccount ? AccountKeychain.load(for: sourceID) : [], for: sourceID)
            return nil
        }
        AccountKeychain.save(accountJars.cookies(for: sourceID), for: sourceID)
        // Signing back in to the same account brings back its sync choices.
        var signedOut = Self.load([String: SavedAccount].self, Keys.signedOutAccounts, from: defaults) ?? [:]
        let previous = accounts[sourceID] ?? signedOut[sourceID].flatMap { $0.username == account.username ? $0 : nil }
        accounts[sourceID] = SavedAccount(
            username: account.username, signedInAt: Date(), syncedLists: previous?.syncedLists ?? [],
            skippedWorks: previous?.skippedWorks)
        signedOut[sourceID] = nil
        save(signedOut, as: Keys.signedOutAccounts)
        save(accounts, as: Keys.accounts)
        restartRuntime(sourceID)
        return account
    }

    /// Checks the saved session still works. Signs out locally if the site says nobody is signed in.
    @discardableResult
    func checkSignIn(sourceID: String) async throws -> Bool {
        guard accounts[sourceID] != nil else { return false }
        if try await runtime(for: sourceID).getAccount() != nil { return true }
        forgetAccount(sourceID)
        return false
    }

    /// Forgets the session here. Nothing on the site changes.
    func signOut(sourceID: String) {
        let saved = AccountKeychain.load(for: sourceID) + accountJars.cookies(for: sourceID)
        Self.removeSharedCookies(named: Set(saved.map(\.name)), like: saved)
        forgetAccount(sourceID)
    }

    /// Deletes cookies from the shared store that have the same name and site as a
    /// sign-in cookie, left there by apps before 0.5.6.
    private static func removeSharedCookies(named names: Set<String>, like cookies: [HTTPCookie]) {
        let storage = HTTPCookieStorage.shared
        let domains = Set(cookies.map(\.domain))
        for cookie in storage.cookies ?? [] where names.contains(cookie.name) && domains.contains(cookie.domain) {
            storage.deleteCookie(cookie)
        }
    }

    private func forgetAccount(_ sourceID: String) {
        accountJars.set([], for: sourceID)
        AccountKeychain.delete(for: sourceID)
        // Keep which lists were synced, so signing in again doesn't mean setting it all up again.
        if let account = accounts[sourceID] {
            var signedOut = Self.load([String: SavedAccount].self, Keys.signedOutAccounts, from: defaults) ?? [:]
            signedOut[sourceID] = account
            save(signedOut, as: Keys.signedOutAccounts)
        }
        accounts[sourceID] = nil
        save(accounts, as: Keys.accounts)
        restartRuntime(sourceID)
    }

    /// Remembers a work the person removed, so "Keep in sync" leaves it out. Adding it back
    /// by hand clears that.
    private func setSkippedBySync(_ key: WorkKey, _ skipped: Bool) {
        guard var account = accounts[key.sourceID] else { return }
        var works = account.skippedWorks ?? []
        let had = works.contains(key.workID)
        guard had != skipped else { return }
        if skipped { works.append(key.workID) } else { works.removeAll { $0 == key.workID } }
        account.skippedWorks = works
        accounts[key.sourceID] = account
        save(accounts, as: Keys.accounts)
    }

    func setSynced(_ listID: String, _ on: Bool, for sourceID: String) {
        guard var account = accounts[sourceID] else { return }
        account.syncedLists.removeAll { $0 == listID }
        if on { account.syncedLists.append(listID) }
        accounts[sourceID] = account
        save(accounts, as: Keys.accounts)
    }

    func accountLists(sourceID: String) async throws -> [AccountList] {
        try await runtime(for: sourceID).getAccountLists()
    }

    func accountList(sourceID: String, listID: String, page: Int) async throws -> SearchPage {
        try await runtime(for: sourceID).getAccountList(id: listID, page: page)
    }

    /// Marks for later, subscribes or leaves kudos on the site, from a tap on the work's page.
    func setWorkState(_ key: WorkKey, _ action: WorkAction, _ value: Bool) async throws {
        let state = try await runtime(for: key.sourceID).setWorkState(workID: key.workID, action: action, value: value)
        library.update(key) { $0.work?.account = state }
        scheduleSave()
    }

    /// Adds a work from a list to the library without fetching it first. Its chapters come
    /// with the next update check. Returns false when it was already there.
    @discardableResult
    func addToLibrary(_ key: WorkKey, summary: WorkSummary, addedAt: Date = Date()) -> Bool {
        if library[key]?.inLibrary == true { return false }
        ensureRecord(key, summary: summary)
        library.setInLibrary(key, true)
        library.update(key) { $0.addedAt = $0.addedAt ?? addedAt }
        // An Import brings back a work the person had removed; sync can keep it from then on.
        setSkippedBySync(key, false)
        scheduleSave()
        return true
    }

    /// Adds new works from the lists the person chose to keep in sync. Only reads the first
    /// pages, where new bookmarks appear, and never removes anything.
    @discardableResult
    func syncAccountLists(pages: Int = 2) async -> [WorkKey] {
        var added: [WorkKey] = []
        for (sourceID, account) in accounts where !account.syncedLists.isEmpty && manifest(for: sourceID) != nil {
            for listID in account.syncedLists {
                for page in 1...max(1, pages) {
                    guard let result = try? await accountList(sourceID: sourceID, listID: listID, page: page) else { break }
                    var fresh = 0
                    let skipped = Set(account.skippedWorks ?? [])
                    for work in result.results where !skipped.contains(work.id) {
                        let key = WorkKey(sourceID: sourceID, workID: work.id)
                        if addToLibrary(key, summary: work) { added.append(key); fresh += 1 }
                    }
                    // A page with nothing new means the rest is already in the library.
                    if fresh == 0 || !result.hasMore { break }
                }
            }
        }
        if !added.isEmpty { saveNow() }
        return added
    }

    /// One page of a source's browse list. First pages are kept for ten minutes unless
    /// `refresh` is set.
    func listing(sourceID: String, listingID: String, page: Int = 1, refresh: Bool = false) async throws -> SearchPage {
        let key = sourceID + "/" + listingID
        if page == 1, !refresh, let cached = listingCache[key], Date().timeIntervalSince(cached.at) < 600 {
            return cached.page
        }
        let result = try await runtime(for: sourceID).getListing(id: listingID, page: page)
        if page == 1 { listingCache[key] = (Date(), result) }
        return result
    }

    /// A first page already fetched, for showing a list without a spinner.
    func cachedListing(sourceID: String, listingID: String) -> SearchPage? {
        listingCache[sourceID + "/" + listingID]?.page
    }

    private func forgetListings(of sourceID: String) {
        listingCache = listingCache.filter { !$0.key.hasPrefix(sourceID + "/") }
    }

    /// Installed sources the rating setting allows, pinned ones first.
    var visibleSources: [InstalledSource] {
        pinnedFirst(installed.filter { $0.manifest.contentRating <= settings.maxRating })
    }

    var searchableSources: [InstalledSource] {
        visibleSources.filter { !($0.manifest.has(.links) && $0.manifest.capabilities?.count == 1) }
    }

    private func configureRateLimits() {
        let pairs = installed.compactMap { source -> (String, Int)? in
            guard let ms = source.manifest.rateLimit?.minIntervalMs else { return nil }
            return (source.id, ms)
        }
        let network = self.network
        Task {
            for (id, ms) in pairs { await network.setMinimumInterval(.milliseconds(ms), for: id) }
        }
    }

    // MARK: - Library

    func record(_ key: WorkKey) -> WorkRecord? { library[key] }

    /// The work's own choice, else the app default for its format (Settings > Manga direction).
    func readingMode(_ record: WorkRecord) -> ReadingMode {
        if record.format.isText { return .text }
        if let mode = record.settings.readingMode { return mode }
        // A manga source listing a webtoon: its tags say so.
        if settings.webtoonFromTags, let mode = FormatDetector.readingMode(tags: record.allTags, format: record.format) {
            return mode
        }
        return record.format == .manga ? settings.pagedDirection : record.format.defaultReadingMode
    }

    /// Whether image readers trim page margins for this work.
    func cropBorders(for key: WorkKey) -> Bool {
        library[key]?.settings.cropBorders ?? settings.cropBorders
    }

    func format(for summary: WorkSummary, sourceID: String) -> WorkFormat {
        summary.format ?? manifest(for: sourceID)?.defaultFormat ?? .fic
    }

    /// Makes sure a record exists for a work the user is looking at.
    @discardableResult
    func ensureRecord(_ key: WorkKey, summary: WorkSummary) -> WorkRecord {
        if let existing = library[key] { return existing }
        let record = library.upsert(key: key, summary: summary, format: format(for: summary, sourceID: key.sourceID))
        return record
    }

    /// Fetches the work page and chapter list and merges them into the library.
    func refreshWork(_ key: WorkKey, summary: WorkSummary) async throws {
        ensureRecord(key, summary: summary)
        if LocalBooks.isLocal(key) {
            try refreshLocal(key)
            return
        }
        let runtime = try runtime(for: key.sourceID)
        async let w = runtime.getWork(id: key.workID)
        async let c = runtime.getChapters(workID: key.workID)
        let (work, chapters) = try await (w, c)
        let existing = library[key]
        library.upsert(
            key: key, summary: existing?.summary ?? summary, work: work,
            format: existing?.format ?? format(for: summary, sourceID: key.sourceID))
        let keepsProgress = manifest(for: key.sourceID)?.has(.progress) == true && !settings.incognito
        library.update(key) { record in
            _ = UpdateChecker.apply(chapters, to: &record)
            if keepsProgress { UpdateChecker.applySiteProgress(to: &record) }
        }
        scheduleSave()
        if keepsProgress { refreshBadge() }
    }

    func toggleLibrary(_ key: WorkKey) {
        guard let record = library[key] else { return }
        library.setInLibrary(key, !record.inLibrary)
        if record.inLibrary { CustomCovers.remove(record.customCover); library.update(key) { $0.customCover = nil } }
        setSkippedBySync(key, record.inLibrary)
        if !record.inLibrary { Notifications.requestPermissionIfNeeded() }
        scheduleSave()
        refreshBadge()
    }

    func updateRecord(_ key: WorkKey, _ change: (inout WorkRecord) -> Void) {
        library.update(key, change)
        scheduleSave()
    }

    /// Changes the person's own choices for a work (settings, note, tracking), marking it
    /// changed so sync knows this copy is newer.
    func changeRecord(_ key: WorkKey, _ change: (inout WorkRecord) -> Void) {
        library.update(key) { record in
            change(&record)
            record.changedAt = Date()
        }
        scheduleSave()
    }

    func setNote(_ note: String, for key: WorkKey) {
        let trimmed = note.trimmingCharacters(in: .whitespacesAndNewlines)
        changeRecord(key) { $0.note = trimmed.isEmpty ? nil : trimmed }
    }

    /// Uses a picture the person chose as the work's cover. Returns false when it isn't an image.
    @discardableResult
    func setCustomCover(_ data: Data, for key: WorkKey) -> Bool {
        guard let image = UIImage(data: data) else { return false }
        // Big enough for the cover viewer, small enough to back up.
        let longest: CGFloat = 1400
        let scale = min(1, longest / max(image.size.width, image.size.height))
        let size = CGSize(width: image.size.width * scale, height: image.size.height * scale)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let resized = UIGraphicsImageRenderer(size: size, format: format).image { _ in image.draw(in: CGRect(origin: .zero, size: size)) }
        guard let jpeg = resized.jpegData(compressionQuality: 0.85), let name = try? CustomCovers.save(jpeg) else { return false }
        let old = library[key]?.customCover
        changeRecord(key) { $0.customCover = name }
        CustomCovers.remove(old)
        widgets.update(library: library, badge: settings.badgeNewChapters)
        return true
    }

    func clearCustomCover(for key: WorkKey) {
        let old = library[key]?.customCover
        changeRecord(key) { $0.customCover = nil }
        CustomCovers.remove(old)
    }

    func setSkipUpdates(_ skip: Bool, for keys: [WorkKey]) {
        for key in keys { changeRecord(key) { $0.skipUpdates = skip ? true : nil } }
    }

    /// Called by the readers as the person reads. The place is kept aside and reaches the
    /// library when reading pauses (with the save that follows), or every few seconds
    /// during a long unbroken scroll.
    func savePosition(_ position: ReadingPosition, for key: WorkKey) {
        if settings.incognito {
            incognitoPositions[key] = position
            return
        }
        livePositions[key] = position
        if Date().timeIntervalSince(lastPositionFlush) >= 5 { flushPositions() }
        scheduleSave()
    }

    /// The work's place, counting what an open reader has reported since the last save.
    func currentPosition(for key: WorkKey) -> ReadingPosition? {
        incognitoPositions[key] ?? livePositions[key] ?? library[key]?.position
    }

    /// The reader finished a chapter. Incognito leaves no trace of it.
    func readerFinished(_ chapterID: String, in key: WorkKey, words: Int = 0, pages: Int = 0) {
        guard !settings.incognito else { return }
        markRead(chapterID, in: key)
        readingLog.addChapter(words: words, pages: pages)
        scheduleReadingLogSave()
    }

    /// Reading time from an open reader, in seconds since its last report.
    func logReadingTime(_ seconds: TimeInterval, for key: WorkKey) {
        guard !settings.incognito, seconds > 0 else { return }
        readingLog.addTime(seconds, work: key)
        scheduleReadingLogSave()
    }

    private static var readingLogURL: URL? {
        try? FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
            .appendingPathComponent("reading-log.json")
    }

    private static func loadReadingLog() -> ReadingLog {
        guard let url = readingLogURL, let data = try? Data(contentsOf: url),
              let log = try? JSONDecoder().decode(ReadingLog.self, from: data) else { return ReadingLog() }
        return log
    }

    private func scheduleReadingLogSave() {
        readingLogSave?.cancel()
        readingLogSave = Task {
            try? await Task.sleep(nanoseconds: 5_000_000_000)
            guard !Task.isCancelled else { return }
            saveReadingLog()
        }
    }

    func saveReadingLog() {
        guard let url = Self.readingLogURL, let data = try? JSONEncoder().encode(readingLog) else { return }
        saveQueue.async { try? data.write(to: url, options: .atomic) }
    }

    /// Readings from other devices, merged in by sync.
    func setReadingLog(_ log: ReadingLog) {
        readingLog = log
        saveReadingLog()
    }

    /// Incognito turned off: what was read in it is forgotten.
    func leaveIncognito() {
        incognitoPositions.removeAll()
    }

    /// Moves the readers' latest places into the library.
    private func flushPositions() {
        lastPositionFlush = Date()
        guard !livePositions.isEmpty else { return }
        let pending = livePositions
        livePositions = [:]
        for (key, position) in pending {
            library.savePosition(position, for: key)
            pushPageProgress(position, for: key)
        }
    }

    /// Tells a server that keeps reading progress (Komga, Kavita) which page the person is
    /// on, at most every few seconds, so another reader picks up from there.
    private func pushPageProgress(_ position: ReadingPosition, for key: WorkKey) {
        guard let page = position.page, !settings.incognito, manifest(for: key.sourceID)?.has(.progress) == true,
              library[key]?.isRead(position.chapterID) != true else { return }
        let id = key.id + "#" + position.chapterID
        guard pushedPages[id] != page, let runtime = try? runtime(for: key.sourceID) else { return }
        pushedPages[id] = page
        Task {
            try? await runtime.setReadProgress(workID: key.workID, chapterID: position.chapterID, page: page, pageCount: nil, read: false)
        }
    }

    func markRead(_ chapterID: String, in key: WorkKey, _ read: Bool = true) {
        flushPositions()
        let changed = library.markRead(chapterID, in: key, read)
        scheduleSave()
        refreshBadge()
        guard changed else { return }
        readingChanged(key, chapterIDs: [chapterID], read: read)
        guard read else { return }
        let ref = ChapterRef(work: key, chapterID: chapterID)
        Task { await downloadManager.markRead(ref) }
        if let record = library[key] { downloadAhead(record) }
    }

    func markReadThrough(_ chapterID: String, in key: WorkKey) {
        let before = library[key]?.readChapterIDs ?? []
        library.markReadThrough(chapterID, in: key)
        scheduleSave()
        refreshBadge()
        let added = (library[key]?.readChapterIDs ?? []).subtracting(before)
        if !added.isEmpty { readingChanged(key, chapterIDs: Array(added), read: true) }
    }

    /// Marks several chapters read or unread at once, for selections in the chapter list.
    func setRead(_ chapterIDs: [String], in key: WorkKey, _ read: Bool) {
        flushPositions()
        var changed: [String] = []
        for id in chapterIDs where library.markRead(id, in: key, read) { changed.append(id) }
        scheduleSave()
        refreshBadge()
        guard !changed.isEmpty else { return }
        readingChanged(key, chapterIDs: changed, read: read)
        if read {
            for id in changed { Task { await downloadManager.markRead(ChapterRef(work: key, chapterID: id)) } }
        }
    }

    /// Tells trackers and self-hosted servers what changed.
    private func readingChanged(_ key: WorkKey, chapterIDs: [String], read: Bool) {
        guard !settings.incognito, let record = library[key] else { return }
        if settings.trackAutomatically, !(record.trackers ?? [:]).isEmpty {
            Task { await trackers.pushProgress(for: key) }
        }
        if manifest(for: key.sourceID)?.has(.progress) == true, let runtime = try? runtime(for: key.sourceID) {
            let ids = chapterIDs
            Task {
                for id in ids {
                    try? await runtime.setReadProgress(workID: key.workID, chapterID: id, page: nil, pageCount: nil, read: read)
                }
            }
        }
    }

    /// The text style for a work: its own, if it has one, else the app's.
    func readerStyle(for key: WorkKey?) -> ReaderStyle {
        key.flatMap { library[$0]?.settings.readerStyle } ?? settings.readerStyle
    }

    /// Changes the style the work uses: its own when it has one, else the app's.
    func setReaderStyle(_ style: ReaderStyle, for key: WorkKey?) {
        if let key, library[key]?.settings.readerStyle != nil {
            updateRecord(key) { $0.settings.readerStyle = style }
        } else {
            settings.readerStyle = style
        }
    }

    func autoScrollSpeed(for key: WorkKey) -> Double {
        library[key]?.settings.autoScrollSpeed ?? settings.autoScrollSpeed
    }

    // MARK: - Saved searches

    var savedSearches: [SavedSearch] { library.allSavedSearches }

    func savedSearch(sourceID: String, query: String, filters: [String: [String]]) -> SavedSearch? {
        savedSearches.first { $0.matches(sourceID: sourceID, query: query, filters: filters) }
    }

    /// Keeps a search. `seen` are the results on screen, which aren't new.
    func saveSearch(sourceID: String, name: String, query: String, filters: [String: [String]], seen: [String]) {
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        var search = SavedSearch(
            sourceID: sourceID, name: trimmed.isEmpty ? "Saved search" : trimmed,
            query: query.trimmingCharacters(in: .whitespaces), filters: filters)
        search.markSeen(seen)
        library.savedSearches = library.allSavedSearches + [search]
        scheduleSave()
    }

    func removeSavedSearch(_ id: UUID) {
        library.removeSavedSearch(id)
        scheduleSave()
    }

    func renameSavedSearch(_ id: UUID, to name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return }
        library.updateSavedSearch(id) { $0.name = trimmed }
        scheduleSave()
    }

    /// The person opened a saved search and these results came back. Returns the ones
    /// that are new since they last looked, and counts them all as seen from now on.
    func viewedSavedSearch(_ id: UUID, resultIDs: [String]) -> Set<String> {
        guard let search = savedSearches.first(where: { $0.id == id }) else { return [] }
        let fresh = Set(search.newIDs(in: resultIDs))
        library.updateSavedSearch(id) { $0.markSeen(resultIDs) }
        scheduleSave()
        return fresh
    }

    /// Asks each saved search's source for its first page and counts what's new. Searches
    /// checked in the last half hour are left alone unless `force` is set.
    func refreshSavedSearches(force: Bool = false) async {
        guard !isCheckingSavedSearches else { return }
        isCheckingSavedSearches = true
        defer { isCheckingSavedSearches = false }
        for search in savedSearches {
            if !force, let checked = search.checkedAt, Date().timeIntervalSince(checked) < 1800 { continue }
            guard visibleSources.contains(where: { $0.id == search.sourceID }),
                  let runtime = try? runtime(for: search.sourceID),
                  let page = try? await runtime.search(query: search.query, page: 1, filters: search.filters) else { continue }
            library.updateSavedSearch(search.id) { $0.checked(page.results.map(\.id)) }
        }
        scheduleSave()
    }

    // MARK: - Shelves

    var shelves: [CustomShelf] { library.allShelves }

    @discardableResult
    func createShelf(named name: String, adding keys: [WorkKey] = []) -> UUID? {
        guard !name.trimmingCharacters(in: .whitespaces).isEmpty else { return nil }
        let id = library.addShelf(named: name)
        if !keys.isEmpty { library.setShelf(id, contains: true, keys) }
        scheduleSave()
        return id
    }

    func renameShelf(_ id: UUID, to name: String) {
        library.renameShelf(id, to: name)
        scheduleSave()
    }

    func deleteShelf(_ id: UUID) {
        library.removeShelf(id)
        scheduleSave()
    }

    func updateShelf(_ id: UUID, _ change: (inout CustomShelf) -> Void) {
        library.updateShelf(id, change)
        scheduleSave()
    }

    func moveShelves(from source: IndexSet, to destination: Int) {
        library.moveShelves(from: source, to: destination)
        scheduleSave()
    }

    func setShelf(_ id: UUID, contains: Bool, _ keys: [WorkKey]) {
        library.setShelf(id, contains: contains, keys)
        scheduleSave()
    }

    // MARK: - Series

    /// Whether the work's source can list a series in the app.
    func canListSeries(_ sourceID: String) -> Bool {
        (try? runtime(for: sourceID))?.implements("getSeries") ?? false
    }

    // MARK: - Highlights

    func addHighlight(_ highlight: Highlight, to key: WorkKey) {
        library.addHighlight(highlight, to: key)
        scheduleSave()
    }

    func removeHighlight(_ id: UUID, from key: WorkKey) {
        library.removeHighlight(id, from: key)
        scheduleSave()
    }

    func setHighlightNote(_ id: UUID, note: String, in key: WorkKey) {
        library.setHighlightNote(id, note: note, in: key)
        scheduleSave()
    }

    /// Moves a work to another source, keeping read chapters, place, settings, glossary and highlights.
    /// Downloads from the old source are deleted, since nothing can open them any more.
    func migrate(_ old: WorkKey, to key: WorkKey, summary: WorkSummary, work: Work?, chapters: [Chapter]) {
        guard let record = library[old], old != key else { return }
        let next = Migration.migrate(
            record, to: key, summary: summary, work: work, chapters: chapters,
            format: format(for: summary, sourceID: key.sourceID))
        library.replace(old, with: next)
        scheduleSave()
        refreshBadge()
        Task { await downloadManager.deleteWork(old) }
        if next.inLibrary { downloadAhead(next) }
    }

    /// Takes a work out of History. `keepPlace` leaves its reading place alone, so a work
    /// in the library still continues where it was.
    func removeFromHistory(_ key: WorkKey, keepPlace: Bool = false) {
        livePositions[key] = nil
        library.update(key) {
            $0.lastReadAt = nil
            if !keepPlace { $0.position = nil }
        }
        scheduleSave()
    }

    func markUpdatesSeen() {
        library.lastViewedUpdatesAt = Date()
        scheduleSave()
    }

    // MARK: - Chapter content

    /// Content for one chapter: the downloaded copy if there is one, else from the source.
    /// Chapter links are handed to whichever installed source reads that site.
    func content(for ref: ChapterRef, chapter: Chapter?) async throws -> ChapterContent {
        if LocalBooks.isLocal(ref.work) {
            guard let localFiles else { throw LocalFileError.missing }
            let book = try localFiles.load(ref.work.workID)
            return try book.content(of: ref.chapterID, in: localFiles.folder(book.id))
        }
        if let local = await downloadManager.localContent(for: ref) { return local }
        // A chapter that already points at a site some source reads goes straight there.
        // Otherwise the work's own source answers, and may hand back a link (a discovery
        // source turns its redirect into the translator's chapter URL).
        if let link = chapter?.link, linkHandler(for: link) != nil {
            return try await resolve(link: link)
        }
        let content = try await runtime(for: ref.work.sourceID).getChapterContent(workID: ref.work.workID, chapterID: ref.chapterID)
        if case let .link(url) = content { return try await resolve(link: url) }
        return content
    }

    func linkHandler(for url: URL) -> InstalledSource? {
        visibleSources.first { $0.manifest.has(.links) && DomainPolicy(patterns: $0.manifest.domains).allows(url) }
    }

    func resolve(link url: URL) async throws -> ChapterContent {
        guard let handler = linkHandler(for: url) else { throw UnhandledLink(url: url) }
        let content = try await runtime(for: handler.id).resolveLink(url)
        if case .link = content { throw UnhandledLink(url: url) }
        return content
    }

    /// Reader mode for a chapter link: fetch the page and keep only its text.
    func readerMode(_ url: URL) async throws -> ChapterContent {
        guard url.scheme == "https" || url.scheme == "http" else { throw URLError(.unsupportedURL) }
        let response = try await network.fetch(URLRequest(url: url), sourceID: "reader-mode")
        guard (200..<300).contains(response.status) else { throw URLError(.badServerResponse) }
        let article = try ReaderMode.extract(html: response.body, url: URL(string: response.url) ?? url)
        guard article.wordCount > 50 else {
            throw URLError(.cannotParseResponse, userInfo: [NSLocalizedDescriptionKey: "Couldn't find the chapter text on that page."])
        }
        return .text(html: article.html, notesBefore: nil, notesAfter: nil)
    }

    /// For the download queue: like `content`, but falls back to reader mode for links.
    fileprivate func contentForDownload(_ ref: ChapterRef) async throws -> ChapterContent {
        let chapter = library[ref.work]?.chapters.first { $0.id == ref.chapterID }
        do {
            return try await content(for: ref, chapter: chapter)
        } catch let error as UnhandledLink {
            return try await readerMode(error.url)
        }
    }

    // MARK: - Imported files

    /// Imports EPUB, PDF, CBZ and CBR files into the library. Opens the work when it's just one.
    func importFiles(_ urls: [URL]) async {
        guard let localFiles else { return }
        var imported: [WorkKey] = []
        var failures: [String] = []
        for url in urls {
            let name = url.lastPathComponent
            importingFiles.append(name)
            defer { importingFiles.removeAll { $0 == name } }
            let access = url.startAccessingSecurityScopedResource()
            defer { if access { url.stopAccessingSecurityScopedResource() } }
            do {
                let book = try await Task.detached(priority: .userInitiated) { try localFiles.importFile(at: url) }.value
                addLocal(book)
                imported.append(book.key)
            } catch {
                failures.append(error.readable)
            }
            // Files shared into the app arrive in its Inbox; they're copied now, so drop the original.
            if url.path.contains("/Inbox/") { try? FileManager.default.removeItem(at: url) }
        }
        if imported.count == 1 { pendingOpen = imported[0] }
        if !failures.isEmpty {
            lastError = failures.joined(separator: "\n")
            showingError = true
        }
    }

    private func addLocal(_ book: LocalBook) {
        guard let localFiles else { return }
        let folder = localFiles.folder(book.id)
        library.upsert(key: book.key, summary: book.summary(in: folder), work: book.work(in: folder), chapters: book.chapters, format: book.format)
        library.setInLibrary(book.key, true)
        saveNow()
    }

    private func refreshLocal(_ key: WorkKey) throws {
        guard let localFiles else { throw LocalFileError.missing }
        let book = try localFiles.load(key.workID)
        let folder = localFiles.folder(book.id)
        let existing = library[key]
        library.upsert(key: key, summary: book.summary(in: folder), work: book.work(in: folder), chapters: book.chapters,
                       format: existing?.format ?? book.format)
        scheduleSave()
    }

    /// iOS moves the app's folder when it updates the app, so covers saved with the old path are re-pointed.
    private func relinkLocalCovers() {
        guard let localFiles else { return }
        for record in library.records.values where LocalBooks.isLocal(record.key) {
            guard let book = try? localFiles.load(record.key.workID) else { continue }
            let folder = localFiles.folder(book.id)
            library.update(record.key) {
                $0.summary.coverURL = book.summary(in: folder).coverURL
                $0.work?.coverURL = $0.summary.coverURL
            }
        }
    }

    /// Removes an imported file from the device and the library.
    func deleteLocal(_ key: WorkKey) {
        guard LocalBooks.isLocal(key) else { return }
        localFiles?.delete(key.workID)
        library.records[key.id] = nil
        saveNow()
        refreshBadge()
    }

    // MARK: - Downloads

    func download(_ chapters: [Chapter], of record: WorkRecord, automatic: Bool = false) {
        // Imported files are already on the device.
        guard !LocalBooks.isLocal(record.key) else { return }
        let requests = chapters.map {
            DownloadRequest(
                ref: ChapterRef(work: record.key, chapterID: $0.id), workTitle: record.title, chapterTitle: $0.title,
                format: record.format, coverURL: record.coverURL, automatic: automatic)
        }
        Task { await downloadManager.enqueue(requests) }
    }

    /// "Mark as Read" on a new-chapter alert.
    func markNewChaptersRead(_ chapterIDs: [String], in key: WorkKey) {
        for id in chapterIDs { library.markRead(id, in: key) }
        // Often run from a notification with the app in the background, about to be suspended.
        saveNow(wait: true)
        refreshBadge()
    }

    /// "Download" on a new-chapter alert.
    func downloadChapters(_ chapterIDs: [String], in key: WorkKey) {
        guard let record = library[key] else { return }
        let wanted = Set(chapterIDs)
        let chapters = record.chapters.filter { wanted.contains($0.id) }
        if !chapters.isEmpty { download(chapters, of: record) }
    }

    /// Keeps the next few unread chapters downloaded, for works in the library.
    func downloadAhead(_ record: WorkRecord) {
        guard record.inLibrary, record.settings.autoDownload ?? settings.downloads.autoDownload else { return }
        let upcoming = record.upcomingUnread(settings.downloads.downloadAhead)
            .filter { !downloads.isDownloaded(ChapterRef(work: record.key, chapterID: $0.id)) }
        if !upcoming.isEmpty { download(upcoming, of: record, automatic: true) }
    }

    func deleteDownloads(of key: WorkKey) {
        Task { await downloadManager.deleteWork(key) }
    }

    private func downloadsChanged(_ snapshot: DownloadSnapshot) {
        let newlyBlocked = Set(snapshot.blockedHosts).subtracting(downloads.blockedHosts)
        // The last queued chapter just finished saving.
        if snapshot.jobs.isEmpty, !downloads.jobs.isEmpty, UIApplication.shared.applicationState == .active {
            Haptics.success()
        }
        downloads = snapshot
        widgets.update(downloads: snapshot)
        let alerting = newlyBlocked.filter { !isVerificationMuted($0) }
        if !alerting.isEmpty, UIApplication.shared.applicationState != .active {
            Notifications.postVerificationNeeded(hosts: alerting.sorted())
        }
    }

    // MARK: - Browser checks

    /// Whether `host`'s bot checks are kept quiet: no sheet pops up by itself and no
    /// notification is sent. The person can still verify from the error or the queue.
    func isVerificationMuted(_ host: String) -> Bool {
        let host = host.lowercased()
        return settings.mutedVerificationHosts.contains { host == $0 || host.hasSuffix("." + $0) }
    }

    func setVerificationMuted(_ host: String, _ muted: Bool) {
        let host = host.lowercased()
        settings.mutedVerificationHosts.removeAll { $0 == host }
        if muted { settings.mutedVerificationHosts.append(host) }
    }

    /// The person passed `host`'s bot check in the browser sheet.
    func didVerify(host: String) {
        verifiedCount += 1
        // Screens watching verifiedCount retry; paused downloads for the host resume.
        Task { await downloadManager.unblock(host: host) }
    }

    // MARK: - Update checks

    /// Checks library works for new chapters, queues automatic downloads, and returns what it found.
    ///
    /// With no `keys`, works the update rules leave out (finished, not started, chosen
    /// works and shelves) are skipped unless `force` is set. Named `keys` are always checked.
    @discardableResult
    func checkForUpdates(only keys: Set<WorkKey>? = nil, force: Bool = false) async -> UpdateReport {
        guard !isCheckingUpdates else { return lastReport ?? UpdateReport() }
        isCheckingUpdates = true
        defer { isCheckingUpdates = false }
        if keys == nil { await syncAccountLists() }
        let targets = keys ?? (force ? Set(library.library.map(\.key)) : UpdatePolicy.targets(library, rules: settings.updateRules))

        var runtimesBySource: [String: SourceRuntime] = [:]
        for source in Set(targets.map(\.sourceID)) {
            runtimesBySource[source] = try? runtime(for: source)
        }
        let snapshot = runtimesBySource
        // Imported files never change, so their chapter list is the one already saved.
        let localChapters = Dictionary(uniqueKeysWithValues: library.library
            .filter { LocalBooks.isLocal($0.key) }.map { ($0.key, $0.chapters) })
        let details = settings.refreshDetailsOnUpdate ? WorkDetailsBox() : nil
        let (next, report) = await UpdateChecker.check(library, only: targets) { key in
            if let chapters = localChapters[key] { return chapters }
            guard let runtime = snapshot[key.sourceID] else { throw SourceError.unavailable }
            if let details {
                // New covers, titles and status, when the person asked for them.
                if let work = try? await runtime.getWork(id: key.workID) { await details.set(work, for: key) }
            }
            return try await runtime.getChapters(workID: key.workID)
        }
        let works = await details?.all ?? [:]
        // Keep anything the user changed while the check ran; take only the chapter lists.
        for record in next.library where targets.contains(record.key) {
            library.update(record.key) { current in
                current.chapters = record.chapters
                current.newChapterIDs = record.newChapterIDs.filter { !current.readChapterIDs.contains($0) }
                current.newChapterFoundAt = record.newChapterFoundAt?.filter { current.newChapterIDs.contains($0.key) }
                current.lastNewChapterAt = record.lastNewChapterAt
                current.lastCheckedAt = record.lastCheckedAt
                if let work = works[record.key] {
                    current.work = work
                    current.summary = work.summary.mergingCover(current.summary)
                }
                // A server that keeps reading progress: what it has as read is read here too.
                UpdateChecker.applySiteProgress(to: &current)
            }
        }
        library.lastUpdateCheck = next.lastUpdateCheck
        lastReport = report
        scheduleSave()

        for found in report.found {
            guard let record = library[found.key], record.settings.autoDownload ?? settings.downloads.autoDownload else { continue }
            download(found.newChapters, of: record, automatic: true)
        }
        refreshBadge()
        return report
    }

    /// Checks one shelf's works, including any the rules would skip.
    @discardableResult
    func checkShelf(_ id: UUID) async -> UpdateReport {
        guard let shelf = shelves.first(where: { $0.id == id }) else { return UpdateReport() }
        let keys = Set(shelf.workIDs.compactMap { library.records[$0]?.key })
        return await checkForUpdates(only: keys, force: true)
    }

    /// Checks again the works the last check couldn't reach.
    @discardableResult
    func retryFailedUpdates() async -> UpdateReport {
        guard let failed = lastReport?.failures.keys, !failed.isEmpty else { return lastReport ?? UpdateReport() }
        let previous = lastReport
        var report = await checkForUpdates(only: Set(failed), force: true)
        // Keep the earlier finds, so the summary still shows them.
        if let previous {
            report.found = (previous.found.filter { !report.found.map(\.key).contains($0.key) } + report.found).sorted { $0.title < $1.title }
            lastReport = report
        }
        return report
    }

    /// Runs a check when the app opens, unless one ran in the last ten minutes.
    func checkOnOpenIfDue() {
        if let last = library.lastUpdateCheck, Date().timeIntervalSince(last) < 600 { return }
        guard !library.library.isEmpty else { return }
        Task { await checkForUpdates() }
    }

    func refreshBadge() {
        Notifications.setBadge(settings.badgeNewChapters ? library.newChapterCount : 0)
    }

    // MARK: - Settings

    private func settingsChanged(from old: AppSettings) {
        save(settings, as: Keys.settings)
        if old.incognito && !settings.incognito { leaveIncognito() }
        if settings.appTheme != old.appTheme || settings.pureBlack != old.pureBlack { AppearanceController.apply(settings) }
        if settings.showTabLabels != old.showTabLabels { AppearanceController.applyTabLabels(settings.showTabLabels) }
        if settings.downloads != old.downloads {
            let next = settings.downloads
            Task { await downloadManager.update(settings: next) }
        }
        if settings.maxRating != old.maxRating {
            runtimes.values.forEach { $0.close() }
            runtimes.removeAll()
        }
        if settings.updateInterval != old.updateInterval {
            BackgroundWork.scheduleRefresh(interval: settings.updateInterval)
        }
        if settings.badgeNewChapters != old.badgeNewChapters { refreshBadge() }
    }

    // MARK: - Sync

    /// The library with every open reader's latest place in it, for sync to write.
    func libraryForSync() -> LibraryState {
        flushPositions()
        return library
    }

    /// The library merged with other devices' copies.
    func applySynced(_ merged: LibraryState) {
        flushPositions()
        guard merged != library else { return }
        library = merged
        scheduleSave()
        refreshBadge()
        widgets.update(library: library, badge: settings.badgeNewChapters)
    }

    // MARK: - Backup

    func makeBackup() throws -> Data {
        try LibraryBackup.encoder().encode(backupSnapshot())
    }

    /// What a backup holds, as it is right now. Turning it into a file is the slow part,
    /// which automatic backups do off the main thread.
    func backupSnapshot() -> LibraryBackup {
        // An open reader's latest place belongs in the backup too.
        flushPositions()
        var state = library
        state.records = state.records.filter {
            $0.value.inLibrary || $0.value.lastReadAt != nil || !$0.value.glossary.isEmpty || !($0.value.highlights ?? []).isEmpty
        }
        var backup = LibraryBackup(library: state, settings: settings, repos: repos, sources: installed.map(\.id))
        // Covers the person picked are files, so they travel inside the backup.
        var covers: [String: Data] = [:]
        for record in state.records.values {
            if let name = record.customCover, let data = try? Data(contentsOf: CustomCovers.url(for: name)) { covers[name] = data }
        }
        backup.covers = covers.isEmpty ? nil : covers
        return backup
    }

    /// Merges a backup into this install: its works replace the same works here (others
    /// stay), its repos are added, and its sources are installed again from those repos.
    func restore(_ backup: LibraryBackup) async -> RestoreReport {
        var report = RestoreReport()
        for (name, data) in backup.covers ?? [:] where !name.contains("/") && !CustomCovers.exists(name) {
            try? FileManager.default.createDirectory(at: CustomCovers.folder, withIntermediateDirectories: true)
            try? data.write(to: CustomCovers.url(for: name), options: .atomic)
        }
        for (id, var record) in backup.library.records {
            // A cover is a file name in the covers folder, never a path out of it.
            if let cover = record.customCover, cover.contains("/") || !CustomCovers.exists(cover) { record.customCover = nil }
            library.records[id] = record
            report.works += 1
        }
        if library.lastUpdateCheck == nil { library.lastUpdateCheck = backup.library.lastUpdateCheck }
        // Saved searches and shelves from the backup join the ones here.
        let knownSearches = Set(library.allSavedSearches.map(\.id))
        let addedSearches = backup.library.allSavedSearches.filter { !knownSearches.contains($0.id) }
        if !addedSearches.isEmpty { library.savedSearches = library.allSavedSearches + addedSearches }
        for shelf in backup.library.allShelves {
            if library.allShelves.contains(where: { $0.id == shelf.id }) {
                let keys = shelf.workIDs.compactMap { id in library.records[id]?.key }
                library.setShelf(shelf.id, contains: true, keys)
            } else {
                library.shelves = library.allShelves + [shelf]
            }
        }
        if let restored = backup.settings { settings = restored }
        saveNow()

        for repo in backup.repos where !repos.contains(where: { $0.url == repo.url }) {
            guard let index = try? await client.fetchIndex(repo.url) else { continue }
            addRepo(url: repo.url, index: index)
            report.repos += 1
        }
        let wanted = backup.sources.filter { id in !installed.contains { $0.id == id } }
        var missing = Set(wanted)
        for repo in repos where !missing.isEmpty {
            guard let index = try? await client.fetchIndex(repo.url) else { continue }
            for entry in index.sources where missing.contains(entry.id) {
                await install(entry, index: index, repo: repo.url)
                if installed.contains(where: { $0.id == entry.id }) {
                    missing.remove(entry.id)
                    report.sourcesInstalled += 1
                }
            }
        }
        report.sourcesMissing = missing.sorted()
        refreshBadge()
        return report
    }

    // MARK: - Helpers

    func report(_ error: Error) {
        lastError = error.readable
        showingError = true
    }

    /// Saves the library a moment after the last change.
    func scheduleSave() {
        saveTask?.cancel()
        saveTask = Task {
            try? await Task.sleep(nanoseconds: 800_000_000)
            guard !Task.isCancelled else { return }
            saveNow()
        }
    }

    /// Saves the library. The file is written off the main thread, so a big library
    /// doesn't cause a hitch just as scrolling stops; `wait` holds on until it's written,
    /// for when the app is about to be suspended.
    func saveNow(wait: Bool = false) {
        saveTask?.cancel()
        flushPositions()
        var state = library
        // Works only browsed (not saved, never read, no glossary or highlights) aren't worth keeping.
        state.records = state.records.filter {
            $0.value.inLibrary || $0.value.lastReadAt != nil || !$0.value.glossary.isEmpty || !($0.value.highlights ?? []).isEmpty
        }
        if let file = libraryFile {
            let snapshot = state
            if wait {
                saveQueue.sync { try? file.save(snapshot) }
            } else {
                saveQueue.async { try? file.save(snapshot) }
            }
        }
        widgets.update(library: library, badge: settings.badgeNewChapters)
    }

    private func save<T: Encodable>(_ value: T, as key: String) {
        defaults.set(try? JSONEncoder().encode(value), forKey: key)
    }

    private static func load<T: Decodable>(_ type: T.Type, _ key: String, from defaults: UserDefaults) -> T? {
        defaults.data(forKey: key).flatMap { try? JSONDecoder().decode(T.self, from: $0) }
    }
}

/// Work pages fetched during an update check, gathered from its parallel fetches.
private actor WorkDetailsBox {
    private(set) var all: [WorkKey: Work] = [:]
    func set(_ work: Work, for key: WorkKey) { all[key] = work }
}

extension WorkSummary {
    /// The source's fresh summary, keeping the old cover if the new one has none.
    fileprivate func mergingCover(_ old: WorkSummary) -> WorkSummary {
        var s = self
        if s.coverURL == nil { s.coverURL = old.coverURL }
        if s.blurb == nil { s.blurb = old.blurb }
        return s
    }
}

/// Lets the download queue ask the app for chapter content.
private final class ResolverBox: ChapterResolver, @unchecked Sendable {
    weak var model: AppModel?

    func content(for ref: ChapterRef) async throws -> ChapterContent {
        guard let model = await MainActor.run(body: { self.model }) else { throw SourceError.unavailable }
        return try await model.contentForDownload(ref)
    }
}
