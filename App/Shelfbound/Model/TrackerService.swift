import AuthenticationServices
import Foundation
import LibraryKit
import Observation
import ShelfCore
import UIKit

/// A series a tracker found for a search.
struct TrackerSearchResult: Identifiable, Hashable {
    var id: String
    var title: String
    var url: URL?
    var coverURL: URL?
    var chapters: Int?
    var detail: String?
}

enum TrackerError: LocalizedError {
    case needsClientID(TrackerKind)
    case notSignedIn(TrackerKind)
    case server(String)
    case cancelled

    var errorDescription: String? {
        switch self {
        case let .needsClientID(kind):
            "\(kind.name) needs a client ID. Make one on \(kind.name)'s developer page with the redirect address shelfbound://\(kind.rawValue), then paste it in Settings > Tracking."
        case let .notSignedIn(kind): "Sign in to \(kind.name) in Settings > Tracking first."
        case let .server(message): message
        case .cancelled: "Sign-in was cancelled."
        }
    }
}

/// AniList, MyAnimeList and MangaUpdates: signing in, finding a work's entry, and sending
/// progress as chapters are read. Tokens are kept in the Keychain. Progress only ever
/// goes up, so reading an old chapter again doesn't undo the tracker.
@MainActor
@Observable
final class TrackerService {
    /// Who is signed in to each tracker.
    private(set) var accounts: [TrackerKind: String] = [:]
    private(set) var isBulkLinking = false
    private(set) var bulkProgress: (done: Int, total: Int) = (0, 0)

    @ObservationIgnored private let defaults = UserDefaults.standard
    @ObservationIgnored private var authSession: ASWebAuthenticationSession?
    @ObservationIgnored private let anchor = AuthAnchor()
    @ObservationIgnored private let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 20
        return URLSession(configuration: config)
    }()
    /// The tracker a sign-in is under way for. A sign-in link that arrives at any other
    /// time is ignored, so a web page or another app can't sign the person in to an
    /// account of its choosing.
    @ObservationIgnored private var signingIn: TrackerKind?
    /// Pushes waiting per work, so marking ten chapters read sends one update.
    @ObservationIgnored private var pending: [WorkKey: Task<Void, Never>] = [:]

    private static let accountsKey = "trackers.accounts"

    init() {
        if let saved = defaults.dictionary(forKey: Self.accountsKey) as? [String: String] {
            for (id, name) in saved { if let kind = TrackerKind(rawValue: id) { accounts[kind] = name } }
        }
    }

    func isSignedIn(_ kind: TrackerKind) -> Bool { accounts[kind] != nil }

    private func saveAccounts() {
        defaults.set(Dictionary(uniqueKeysWithValues: accounts.map { ($0.key.rawValue, $0.value) }), forKey: Self.accountsKey)
    }

    private func token(_ kind: TrackerKind) -> String? { SecretStore.load("token", for: "tracker." + kind.rawValue) }

    private func setToken(_ token: String?, _ kind: TrackerKind) {
        if let token { SecretStore.save(token, "token", for: "tracker." + kind.rawValue) } else {
            SecretStore.delete("token", for: "tracker." + kind.rawValue)
        }
    }

    // MARK: - Signing in

    /// Whether a `shelfbound://` link is a tracker's sign-in coming back.
    static func handles(_ url: URL) -> Bool {
        ["anilist", "myanimelist"].contains(url.host?.lowercased() ?? "")
    }

    /// A sign-in that came back through the app's link handler instead of the sign-in sheet.
    func finishSignIn(_ url: URL) async {
        guard let signingIn, signingIn.rawValue == url.host?.lowercased() else { return }
        do {
            switch signingIn {
            case .anilist: try await finishAniList(url)
            case .myanimelist: try await finishMAL(url, verifier: SecretStore.load("verifier", for: "tracker.myanimelist") ?? "")
            case .mangaupdates: break
            }
        } catch {
            AppModel.shared.report(error)
        }
    }

    func signIn(_ kind: TrackerKind) async throws {
        let settings = AppModel.shared.settings
        signingIn = kind
        defer { signingIn = nil }
        switch kind {
        case .anilist:
            let id = settings.aniListClientID.trimmingCharacters(in: .whitespaces)
            guard !id.isEmpty else { throw TrackerError.needsClientID(kind) }
            var c = URLComponents(string: "https://anilist.co/api/v2/oauth/authorize")!
            c.queryItems = [.init(name: "client_id", value: id), .init(name: "response_type", value: "token")]
            let callback = try await authenticate(c.url!)
            try await finishAniList(callback)
        case .myanimelist:
            let id = settings.malClientID.trimmingCharacters(in: .whitespaces)
            guard !id.isEmpty else { throw TrackerError.needsClientID(kind) }
            // PKCE with the plain method, the only one MyAnimeList supports.
            let verifier = (0..<64).map { _ in "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~".randomElement()! }
            let code = String(verifier)
            SecretStore.save(code, "verifier", for: "tracker.myanimelist")
            var c = URLComponents(string: "https://myanimelist.net/v1/oauth2/authorize")!
            c.queryItems = [
                .init(name: "response_type", value: "code"), .init(name: "client_id", value: id),
                .init(name: "code_challenge", value: code), .init(name: "code_challenge_method", value: "plain"),
                .init(name: "redirect_uri", value: "shelfbound://myanimelist"),
            ]
            let callback = try await authenticate(c.url!)
            try await finishMAL(callback, verifier: code)
        case .mangaupdates:
            break // Signs in with a user name and password; see `signInMangaUpdates`.
        }
    }

    private func authenticate(_ url: URL) async throws -> URL {
        try await withCheckedThrowingContinuation { continuation in
            let session = ASWebAuthenticationSession(url: url, callbackURLScheme: DeepLink.scheme) { callback, error in
                if let callback {
                    continuation.resume(returning: callback)
                } else {
                    continuation.resume(throwing: (error as? ASWebAuthenticationSessionError)?.code == .canceledLogin
                        ? TrackerError.cancelled : (error ?? TrackerError.cancelled))
                }
            }
            session.presentationContextProvider = anchor
            session.prefersEphemeralWebBrowserSession = false
            authSession = session
            session.start()
        }
    }

    private func finishAniList(_ url: URL) async throws {
        // shelfbound://anilist#access_token=…&token_type=Bearer&expires_in=…
        let fragment = url.fragment ?? url.query ?? ""
        let items = URLComponents(string: "x://x?" + fragment)?.queryItems ?? []
        guard let token = items.first(where: { $0.name == "access_token" })?.value else {
            throw TrackerError.server("AniList didn't send a sign-in token.")
        }
        setToken(token, .anilist)
        let viewer = try await aniList("query { Viewer { id name } }", [:])
        guard let me = (viewer["Viewer"] as? [String: Any]), let name = me["name"] as? String else {
            throw TrackerError.server("AniList didn't say who signed in.")
        }
        if let id = me["id"] as? Int { defaults.set(id, forKey: "trackers.anilist.user") }
        accounts[.anilist] = name
        saveAccounts()
    }

    private func finishMAL(_ url: URL, verifier: String) async throws {
        guard let code = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "code" })?.value else {
            throw TrackerError.server("MyAnimeList didn't send a sign-in code.")
        }
        let id = AppModel.shared.settings.malClientID.trimmingCharacters(in: .whitespaces)
        try await malToken([
            "client_id": id, "grant_type": "authorization_code", "code": code,
            "code_verifier": verifier, "redirect_uri": "shelfbound://myanimelist",
        ])
        SecretStore.delete("verifier", for: "tracker.myanimelist")
        let me = try await mal("GET", "users/@me", [:])
        accounts[.myanimelist] = me["name"] as? String ?? "Signed in"
        saveAccounts()
    }

    private func malToken(_ form: [String: String]) async throws {
        var request = URLRequest(url: URL(string: "https://myanimelist.net/v1/oauth2/token")!)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.httpBody = Self.formBody(form)
        let json = try await send(request)
        guard let access = json["access_token"] as? String else { throw TrackerError.server("MyAnimeList refused the sign-in.") }
        setToken(access, .myanimelist)
        if let refresh = json["refresh_token"] as? String { SecretStore.save(refresh, "refresh", for: "tracker.myanimelist") }
    }

    func signInMangaUpdates(username: String, password: String) async throws {
        var request = URLRequest(url: URL(string: "https://api.mangaupdates.com/v1/account/login")!)
        request.httpMethod = "PUT"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: ["username": username, "password": password])
        let json = try await send(request)
        guard let context = json["context"] as? [String: Any], let token = context["session_token"] as? String else {
            throw TrackerError.server((json["reason"] as? String) ?? "MangaUpdates refused the sign-in.")
        }
        // The password isn't kept; the session lasts until signed out.
        setToken(token, .mangaupdates)
        accounts[.mangaupdates] = username
        saveAccounts()
    }

    func signOut(_ kind: TrackerKind) {
        setToken(nil, kind)
        SecretStore.delete("refresh", for: "tracker." + kind.rawValue)
        accounts[kind] = nil
        saveAccounts()
    }

    // MARK: - Finding and linking

    func search(_ kind: TrackerKind, _ query: String) async throws -> [TrackerSearchResult] {
        guard isSignedIn(kind) else { throw TrackerError.notSignedIn(kind) }
        switch kind {
        case .anilist:
            let data = try await aniList("""
                query ($search: String) { Page(perPage: 15) { media(search: $search, type: MANGA) {
                  id title { romaji english } chapters siteUrl status format coverImage { medium } } } }
                """, ["search": query])
            let media = ((data["Page"] as? [String: Any])?["media"] as? [[String: Any]]) ?? []
            return media.compactMap { m in
                guard let id = m["id"] as? Int else { return nil }
                let title = m["title"] as? [String: Any]
                return TrackerSearchResult(
                    id: String(id), title: (title?["english"] as? String) ?? (title?["romaji"] as? String) ?? "Untitled",
                    url: (m["siteUrl"] as? String).flatMap(URL.init(string:)),
                    coverURL: ((m["coverImage"] as? [String: Any])?["medium"] as? String).flatMap(URL.init(string:)),
                    chapters: m["chapters"] as? Int,
                    detail: [m["format"] as? String, (m["status"] as? String)?.capitalized].compactMap { $0 }.joined(separator: " · "))
            }
        case .myanimelist:
            let json = try await mal("GET", "manga", ["q": String(query.prefix(64)), "limit": "15", "fields": "num_chapters,media_type,status"])
            let items = (json["data"] as? [[String: Any]]) ?? []
            return items.compactMap { item in
                guard let node = item["node"] as? [String: Any], let id = node["id"] as? Int else { return nil }
                return TrackerSearchResult(
                    id: String(id), title: node["title"] as? String ?? "Untitled",
                    url: URL(string: "https://myanimelist.net/manga/\(id)"),
                    coverURL: ((node["main_picture"] as? [String: Any])?["medium"] as? String).flatMap(URL.init(string:)),
                    chapters: (node["num_chapters"] as? Int).flatMap { $0 > 0 ? $0 : nil },
                    detail: (node["media_type"] as? String)?.replacingOccurrences(of: "_", with: " ").capitalized)
            }
        case .mangaupdates:
            var request = try muRequest("POST", "series/search")
            request.httpBody = try JSONSerialization.data(withJSONObject: ["search": query, "perpage": 15])
            let json = try await send(request)
            let results = (json["results"] as? [[String: Any]]) ?? []
            return results.compactMap { result in
                guard let record = result["record"] as? [String: Any], let id = record["series_id"] as? Int else { return nil }
                return TrackerSearchResult(
                    id: String(id), title: (record["title"] as? String)?.strippingHTML ?? "Untitled",
                    url: (record["url"] as? String).flatMap(URL.init(string:)),
                    coverURL: (((record["image"] as? [String: Any])?["url"] as? [String: Any])?["thumb"] as? String).flatMap(URL.init(string:)),
                    chapters: nil, detail: (record["type"] as? String).map { "\($0)" + ((record["year"] as? String).map { " · \($0)" } ?? "") })
            }
        }
    }

    /// Links a work to a series on a tracker, keeps the tracker's status and score if the
    /// person already had it there, and sends what's been read since.
    func link(_ key: WorkKey, to result: TrackerSearchResult, on kind: TrackerKind) async throws {
        var link = TrackerLink(tracker: kind.rawValue, remoteID: result.id, title: result.title, url: result.url,
                               status: .reading, total: result.chapters)
        if let remote = try? await remoteEntry(kind, id: result.id) {
            link.status = remote.status
            link.progress = remote.progress
            link.score = remote.score
            link.entryID = remote.entryID
        } else {
            link.status = (AppModel.shared.record(key)?.isStarted ?? false) ? .reading : .planning
        }
        AppModel.shared.changeRecord(key) { record in
            var trackers = record.trackers ?? [:]
            trackers[kind.rawValue] = link
            record.trackers = trackers
        }
        try await push(key, kind: kind, force: true)
    }

    func unlink(_ key: WorkKey, from kind: TrackerKind) {
        AppModel.shared.changeRecord(key) { record in
            record.trackers?[kind.rawValue] = nil
            if record.trackers?.isEmpty == true { record.trackers = nil }
        }
    }

    /// Changes the status or score the person set by hand, and sends it.
    func update(_ key: WorkKey, kind: TrackerKind, status: TrackStatus? = nil, score: Double?? = nil, progress: Double? = nil) async throws {
        AppModel.shared.changeRecord(key) { record in
            guard var link = record.trackers?[kind.rawValue] else { return }
            if let status { link.status = status }
            if let score { link.score = score }
            if let progress { link.progress = progress }
            link.updatedAt = Date()
            record.trackers?[kind.rawValue] = link
        }
        try await send(key, kind: kind)
    }

    /// Called as chapters are read. Waits a moment so a run of marks sends one update.
    func pushProgress(for key: WorkKey) async {
        pending[key]?.cancel()
        pending[key] = Task {
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            guard !Task.isCancelled else { return }
            for kind in TrackerKind.allCases where isSignedIn(kind) {
                try? await push(key, kind: kind, force: false)
            }
            pending[key] = nil
        }
    }

    private func push(_ key: WorkKey, kind: TrackerKind, force: Bool) async throws {
        guard let record = AppModel.shared.record(key), var link = record.trackers?[kind.rawValue] else { return }
        let read = TrackerProgress.chaptersRead(record)
        let status = TrackerProgress.status(for: record, current: link.status)
        guard force || read > link.progress || status != link.status else { return }
        link.progress = max(link.progress, read)
        link.status = status
        if link.status == .reading, link.startedAt == nil { link.startedAt = Date() }
        if link.status == .completed, link.finishedAt == nil { link.finishedAt = Date() }
        link.updatedAt = Date()
        let updated = link
        AppModel.shared.updateRecord(key) { $0.trackers?[kind.rawValue] = updated }
        try await send(key, kind: kind)
    }

    private func send(_ key: WorkKey, kind: TrackerKind) async throws {
        guard isSignedIn(kind), let link = AppModel.shared.record(key)?.trackers?[kind.rawValue] else { return }
        switch kind {
        case .anilist:
            var variables: [String: Any] = ["mediaId": Int(link.remoteID) ?? 0, "status": Self.aniListStatus(link.status), "progress": Int(link.progress)]
            if let score = link.score { variables["scoreRaw"] = Int(score * 10) }
            let data = try await aniList("""
                mutation ($mediaId: Int, $status: MediaListStatus, $progress: Int, $scoreRaw: Int) {
                  SaveMediaListEntry(mediaId: $mediaId, status: $status, progress: $progress, scoreRaw: $scoreRaw) { id } }
                """, variables)
            if let id = (data["SaveMediaListEntry"] as? [String: Any])?["id"] as? Int {
                AppModel.shared.updateRecord(key) { $0.trackers?[kind.rawValue]?.entryID = String(id) }
            }
        case .myanimelist:
            var form = ["status": Self.malStatus(link.status), "num_chapters_read": String(Int(link.progress)),
                        "is_rereading": link.status == .rereading ? "true" : "false"]
            if let score = link.score { form["score"] = String(Int(score.rounded())) }
            _ = try await mal("PATCH", "manga/\(link.remoteID)/my_list_status", form)
        case .mangaupdates:
            let entry: [String: Any] = [
                "series": ["id": Int(link.remoteID) ?? 0], "list_id": Self.muList(link.status),
                "status": ["chapter": Int(link.progress)],
            ]
            var request = try muRequest("POST", link.entryID == nil ? "lists/series" : "lists/series/update")
            request.httpBody = try JSONSerialization.data(withJSONObject: [entry])
            _ = try? await send(request)
            if link.entryID == nil {
                // Already on a list: the add fails, so update instead.
                var update = try muRequest("POST", "lists/series/update")
                update.httpBody = try JSONSerialization.data(withJSONObject: [entry])
                _ = try? await send(update)
                AppModel.shared.updateRecord(key) { $0.trackers?[kind.rawValue]?.entryID = link.remoteID }
            }
            if let score = link.score {
                var rating = try muRequest("PUT", "series/\(link.remoteID)/rating")
                rating.httpBody = try JSONSerialization.data(withJSONObject: ["rating": score])
                _ = try? await send(rating)
            }
        }
    }

    private func remoteEntry(_ kind: TrackerKind, id: String) async throws -> (status: TrackStatus, progress: Double, score: Double?, entryID: String?)? {
        switch kind {
        case .anilist:
            let user = defaults.integer(forKey: "trackers.anilist.user")
            let data = try await aniList("""
                query ($id: Int, $user: Int) { MediaList(mediaId: $id, userId: $user) { id status progress score(format: POINT_10_DECIMAL) } }
                """, ["id": Int(id) ?? 0, "user": user])
            guard let entry = data["MediaList"] as? [String: Any] else { return nil }
            return (Self.status(aniList: entry["status"] as? String), Double(entry["progress"] as? Int ?? 0),
                    (entry["score"] as? Double).flatMap { $0 > 0 ? $0 : nil }, (entry["id"] as? Int).map { String($0) })
        case .myanimelist:
            let json = try await mal("GET", "manga/\(id)", ["fields": "my_list_status"])
            guard let status = json["my_list_status"] as? [String: Any] else { return nil }
            return (Self.status(mal: status["status"] as? String), Double(status["num_chapters_read"] as? Int ?? 0),
                    (status["score"] as? Int).flatMap { $0 > 0 ? Double($0) : nil }, nil)
        case .mangaupdates:
            let json = try await send(try muRequest("GET", "lists/series/\(id)"))
            guard let list = json["list_id"] as? Int else { return nil }
            let chapter = (json["status"] as? [String: Any])?["chapter"] as? Int ?? 0
            let table: [Int: TrackStatus] = [0: .reading, 1: .planning, 2: .completed, 3: .dropped, 4: .paused]
            let status = table[list] ?? .reading
            return (status, Double(chapter), nil, id)
        }
    }

    // MARK: - Linking many at once

    /// Finds library works on a tracker by title and links the ones that clearly match.
    /// Returns how many were linked.
    @discardableResult
    func bulkLink(_ keys: [WorkKey], on kind: TrackerKind) async -> Int {
        guard isSignedIn(kind), !isBulkLinking else { return 0 }
        isBulkLinking = true
        defer { isBulkLinking = false }
        let model = AppModel.shared
        let todo = keys.filter { model.record($0)?.trackers?[kind.rawValue] == nil && !(model.record($0)?.format.isText ?? true) }
        bulkProgress = (0, todo.count)
        var linked = 0
        for key in todo {
            defer { bulkProgress.done += 1 }
            guard let record = model.record(key),
                  let results = try? await search(kind, record.title) else { continue }
            let candidates = results.map { WorkSummary(id: $0.id, title: $0.title) }
            guard let match = TitleMatcher.best(for: record.title, among: candidates, threshold: 0.92),
                  let result = results.first(where: { $0.id == match.id }) else { continue }
            if (try? await link(key, to: result, on: kind)) != nil { linked += 1 }
            // Trackers limit requests; AniList allows about 90 a minute.
            try? await Task.sleep(nanoseconds: 700_000_000)
        }
        return linked
    }

    // MARK: - Requests

    private func aniList(_ query: String, _ variables: [String: Any]) async throws -> [String: Any] {
        guard let token = token(.anilist) else { throw TrackerError.notSignedIn(.anilist) }
        var request = URLRequest(url: URL(string: "https://graphql.anilist.co")!)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        request.httpBody = try JSONSerialization.data(withJSONObject: ["query": query, "variables": variables])
        let json = try await send(request, allowErrors: true)
        if let data = json["data"] as? [String: Any] { return data }
        let message = ((json["errors"] as? [[String: Any]])?.first?["message"] as? String) ?? "AniList didn't answer."
        if message.lowercased().contains("not found") { return [:] }
        if message.lowercased().contains("invalid token") { signOut(.anilist) }
        throw TrackerError.server(message)
    }

    private func mal(_ method: String, _ path: String, _ parameters: [String: String], retried: Bool = false) async throws -> [String: Any] {
        guard let token = token(.myanimelist) else { throw TrackerError.notSignedIn(.myanimelist) }
        var c = URLComponents(string: "https://api.myanimelist.net/v2/" + path)!
        var request: URLRequest
        if method == "GET" {
            c.queryItems = parameters.map { URLQueryItem(name: $0.key, value: $0.value) }
            request = URLRequest(url: c.url!)
        } else {
            request = URLRequest(url: c.url!)
            request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
            request.httpBody = Self.formBody(parameters)
        }
        request.httpMethod = method
        request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        do {
            return try await send(request)
        } catch TrackerError.server(let message) where message.contains("401") && !retried {
            // The token expired: refresh it once and try again.
            guard let refresh = SecretStore.load("refresh", for: "tracker.myanimelist") else { throw TrackerError.notSignedIn(.myanimelist) }
            try await malToken(["client_id": AppModel.shared.settings.malClientID, "grant_type": "refresh_token", "refresh_token": refresh])
            return try await mal(method, path, parameters, retried: true)
        }
    }

    private func muRequest(_ method: String, _ path: String) throws -> URLRequest {
        guard let token = token(.mangaupdates) else { throw TrackerError.notSignedIn(.mangaupdates) }
        var request = URLRequest(url: URL(string: "https://api.mangaupdates.com/v1/" + path)!)
        request.httpMethod = method
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        return request
    }

    private func send(_ request: URLRequest, allowErrors: Bool = false) async throws -> [String: Any] {
        let (data, response) = try await session.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        if !(200..<300).contains(status) && !allowErrors {
            let message = (json["message"] as? String) ?? (json["reason"] as? String) ?? (json["error"] as? String) ?? "The tracker answered \(status)."
            throw TrackerError.server(status == 401 ? "401: \(message)" : message)
        }
        return json
    }

    private static func formBody(_ form: [String: String]) -> Data {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return Data(form.map { key, value in
            "\(key)=\(value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value)"
        }.joined(separator: "&").utf8)
    }

    // MARK: - Status names

    static func aniListStatus(_ status: TrackStatus) -> String {
        switch status {
        case .reading: "CURRENT"
        case .planning: "PLANNING"
        case .completed: "COMPLETED"
        case .paused: "PAUSED"
        case .dropped: "DROPPED"
        case .rereading: "REPEATING"
        }
    }

    static func status(aniList: String?) -> TrackStatus {
        switch aniList {
        case "PLANNING": .planning
        case "COMPLETED": .completed
        case "PAUSED": .paused
        case "DROPPED": .dropped
        case "REPEATING": .rereading
        default: .reading
        }
    }

    static func malStatus(_ status: TrackStatus) -> String {
        switch status {
        case .reading, .rereading: "reading"
        case .planning: "plan_to_read"
        case .completed: "completed"
        case .paused: "on_hold"
        case .dropped: "dropped"
        }
    }

    static func status(mal: String?) -> TrackStatus {
        switch mal {
        case "plan_to_read": .planning
        case "completed": .completed
        case "on_hold": .paused
        case "dropped": .dropped
        default: .reading
        }
    }

    static func muList(_ status: TrackStatus) -> Int {
        switch status {
        case .reading, .rereading: 0
        case .planning: 1
        case .completed: 2
        case .dropped: 3
        case .paused: 4
        }
    }
}

/// Where the sign-in sheet appears.
private final class AuthAnchor: NSObject, ASWebAuthenticationPresentationContextProviding {
    func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        MainActor.assumeIsolated {
            UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
                .flatMap(\.windows).first(where: \.isKeyWindow) ?? ASPresentationAnchor()
        }
    }
}
