import Foundation

/// The `shelfbound://` links the app opens, from Shortcuts, widgets, other apps or a web page.
///
/// - `shelfbound://open?source=…&work=…` a work's page
/// - `shelfbound://read?source=…&work=…[&chapter=…]` straight into the reader
/// - `shelfbound://search?q=…[&source=…]` a search, in every source or one
/// - `shelfbound://library`, `discover`, `search`, `history`, `settings` a tab
/// - `shelfbound://updates`, `downloads`, `insights` those screens
/// - `shelfbound://browse?url=https://…` a website in the in-app browser
/// - `shelfbound://add-repo?url=…` adds a repository, after asking
public enum DeepLink: Sendable, Hashable {
    case addRepo(String)
    case open(WorkKey)
    case read(WorkKey, chapterID: String?)
    case search(query: String, sourceID: String?)
    case tab(Tab)
    case updates
    case downloads
    case insights
    case browse(URL)

    public enum Tab: String, Sendable, Hashable, CaseIterable {
        case discover, search, library, history, settings
    }

    public static let scheme = "shelfbound"

    public static func parse(_ url: URL) -> DeepLink? {
        guard url.scheme?.lowercased() == scheme, let host = url.host?.lowercased() else { return nil }
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        func value(_ name: String) -> String? {
            items.first { $0.name == name }?.value.flatMap { $0.isEmpty ? nil : $0 }
        }
        func work() -> WorkKey? {
            guard let source = value("source"), let id = value("work") else { return nil }
            return WorkKey(sourceID: source, workID: id)
        }
        switch host {
        case "add-repo":
            return value("url").map(DeepLink.addRepo)
        case "open":
            return work().map(DeepLink.open)
        case "read":
            return work().map { DeepLink.read($0, chapterID: value("chapter")) }
        case "search":
            if let query = value("q") ?? value("query") { return .search(query: query, sourceID: value("source")) }
            return .tab(.search)
        case "updates":
            return .updates
        case "downloads":
            return .downloads
        case "insights", "stats":
            return .insights
        case "browse":
            guard let target = value("url").flatMap(URL.init(string:)),
                  let s = target.scheme?.lowercased(), s == "https" || s == "http" else { return nil }
            return .browse(target)
        default:
            return Tab(rawValue: host).map(DeepLink.tab)
        }
    }

    /// The link for this destination.
    public var url: URL {
        var c = URLComponents()
        c.scheme = Self.scheme
        switch self {
        case let .addRepo(target):
            c.host = "add-repo"
            c.queryItems = [URLQueryItem(name: "url", value: target)]
        case let .open(key):
            c.host = "open"
            c.queryItems = [URLQueryItem(name: "source", value: key.sourceID), URLQueryItem(name: "work", value: key.workID)]
        case let .read(key, chapter):
            c.host = "read"
            c.queryItems = [URLQueryItem(name: "source", value: key.sourceID), URLQueryItem(name: "work", value: key.workID)]
                + (chapter.map { [URLQueryItem(name: "chapter", value: $0)] } ?? [])
        case let .search(query, source):
            c.host = "search"
            c.queryItems = [URLQueryItem(name: "q", value: query)] + (source.map { [URLQueryItem(name: "source", value: $0)] } ?? [])
        case let .tab(tab):
            c.host = tab.rawValue
        case .updates:
            c.host = "updates"
        case .downloads:
            c.host = "downloads"
        case .insights:
            c.host = "insights"
        case let .browse(target):
            c.host = "browse"
            c.queryItems = [URLQueryItem(name: "url", value: target.absoluteString)]
        }
        return c.url!
    }
}
