import Foundation
import ShelfCore
import SwiftUI
import UIKit

// The choices behind the newer settings. Each is a plain enum saved by name, so a value
// from a newer build that this one doesn't know falls back to the default.

/// Which way the reader may turn.
enum ReaderOrientation: String, Codable, CaseIterable, Identifiable {
    case free, portrait, landscape
    var id: String { rawValue }

    var label: String {
        switch self {
        case .free: "Follow the device"
        case .portrait: "Portrait"
        case .landscape: "Landscape"
        }
    }

    var mask: UIInterfaceOrientationMask {
        switch self {
        case .free: .all
        case .portrait: .portrait
        case .landscape: .landscape
        }
    }
}

/// Behind the pages of an image reader.
enum ReaderBackground: String, Codable, CaseIterable, Identifiable {
    case black, gray, white, system
    var id: String { rawValue }

    var label: String {
        switch self {
        case .black: "Black"
        case .gray: "Dark grey"
        case .white: "White"
        case .system: "Match the app"
        }
    }

    var color: Color {
        switch self {
        case .black: .black
        case .gray: Color(white: 0.16)
        case .white: .white
        case .system: Color(UIColor.systemBackground)
        }
    }

    var uiColor: UIColor {
        switch self {
        case .black: .black
        case .gray: UIColor(white: 0.16, alpha: 1)
        case .white: .white
        case .system: .systemBackground
        }
    }

    /// Whether text and buttons on it should be light.
    func isDark(_ scheme: ColorScheme) -> Bool {
        switch self {
        case .black, .gray: true
        case .white: false
        case .system: scheme == .dark
        }
    }
}

/// How a paged reader moves between pages.
enum PageTransition: String, Codable, CaseIterable, Identifiable {
    case slide, curl
    var id: String { rawValue }

    var label: String {
        switch self {
        case .slide: "Slide"
        case .curl: "Page curl"
        }
    }
}

/// What a double tap on an Apple Pencil (or a squeeze) does in an image reader.
enum PencilAction: String, Codable, CaseIterable, Identifiable {
    case off, nextPage, autoScroll
    var id: String { rawValue }

    var label: String {
        switch self {
        case .off: "Nothing"
        case .nextPage: "Next page"
        case .autoScroll: "Start or stop auto-scroll"
        }
    }
}

/// Buttons the person can add to the reader's bottom bar.
enum ReaderQuickAction: String, Codable, CaseIterable, Identifiable {
    case markPreviousRead, deleteDownload, download, share, chapterList, bookmarkPage, close
    var id: String { rawValue }

    var label: String {
        switch self {
        case .markPreviousRead: "Mark earlier chapters read"
        case .deleteDownload: "Delete this chapter's download"
        case .download: "Download this chapter"
        case .share: "Share the work"
        case .chapterList: "Chapter list"
        case .bookmarkPage: "Copy a link to this chapter"
        case .close: "Close the reader"
        }
    }

    var systemImage: String {
        switch self {
        case .markPreviousRead: "checkmark.circle"
        case .deleteDownload: "trash"
        case .download: "arrow.down.circle"
        case .share: "square.and.arrow.up"
        case .chapterList: "list.bullet"
        case .bookmarkPage: "link"
        case .close: "xmark"
        }
    }
}

enum AppTheme: String, Codable, CaseIterable, Identifiable {
    case system, light, dark
    var id: String { rawValue }

    var label: String {
        switch self {
        case .system: "Match the device"
        case .light: "Light"
        case .dark: "Dark"
        }
    }

    var scheme: ColorScheme? {
        switch self {
        case .system: nil
        case .light: .light
        case .dark: .dark
        }
    }

    var interfaceStyle: UIUserInterfaceStyle {
        switch self {
        case .system: .unspecified
        case .light: .light
        case .dark: .dark
        }
    }
}

/// Which tab the app opens on.
enum StartTab: String, Codable, CaseIterable, Identifiable {
    case lastUsed, discover, search, library, history
    var id: String { rawValue }

    var label: String {
        switch self {
        case .lastUsed: "The last one used"
        case .discover: "Discover"
        case .search: "Search"
        case .library: "Library"
        case .history: "History"
        }
    }

    var tab: AppTab? {
        switch self {
        case .lastUsed: nil
        case .discover: .discover
        case .search: .search
        case .library: .library
        case .history: .history
        }
    }
}

extension String {
    /// "Just now" becomes "just now", for the middle of a sentence. Dates written with
    /// digits stay as they are.
    var lowercasedFirst: String {
        guard let first, first.isUppercase else { return self }
        return first.lowercased() + dropFirst()
    }
}

/// How dates show in lists ("2 days ago", "29/11/2026").
enum DateStyle: String, Codable, CaseIterable, Identifiable {
    case relative, short, medium, iso
    var id: String { rawValue }

    var label: String {
        switch self {
        case .relative: "Relative (2 days ago)"
        case .short: "Short (\(Self.short.string(Self.sample)))"
        case .medium: "Medium (\(Self.medium.string(Self.sample)))"
        case .iso: "Year first (\(Self.iso.string(Self.sample)))"
        }
    }

    private static let sample = Date(timeIntervalSince1970: 1_790_000_000)

    func string(_ date: Date, now: Date = Date()) -> String {
        switch self {
        case .relative:
            if abs(now.timeIntervalSince(date)) < 60 { return "Just now" }
            return date.formatted(.relative(presentation: .named))
        case .short: return date.formatted(date: .numeric, time: .omitted)
        case .medium: return date.formatted(date: .abbreviated, time: .omitted)
        case .iso: return date.formatted(.iso8601.year().month().day())
        }
    }
}

/// How long the app can be away before it asks for Face ID again.
enum LockDelay: Int, Codable, CaseIterable, Identifiable {
    case immediately = 0, oneMinute = 60, fiveMinutes = 300, fifteenMinutes = 900, oneHour = 3600
    var id: Int { rawValue }

    var label: String {
        switch self {
        case .immediately: "Immediately"
        case .oneMinute: "After 1 minute"
        case .fiveMinutes: "After 5 minutes"
        case .fifteenMinutes: "After 15 minutes"
        case .oneHour: "After 1 hour"
        }
    }
}

enum AutoBackupInterval: String, Codable, CaseIterable, Identifiable {
    case off, daily, weekly
    var id: String { rawValue }

    var label: String {
        switch self {
        case .off: "Off"
        case .daily: "Every day"
        case .weekly: "Every week"
        }
    }

    var seconds: TimeInterval? {
        switch self {
        case .off: nil
        case .daily: 24 * 3600
        case .weekly: 7 * 24 * 3600
        }
    }
}

extension AppTab: Codable, Identifiable {
    var id: String { key }

    var key: String {
        switch self {
        case .discover: "discover"
        case .search: "search"
        case .library: "library"
        case .history: "history"
        case .settings: "settings"
        }
    }

    init?(key: String) {
        guard let tab = AppTab.allCases.first(where: { $0.key == key }) else { return nil }
        self = tab
    }

    init(from decoder: Decoder) throws {
        let key = try decoder.singleValueContainer().decode(String.self)
        guard let tab = AppTab(key: key) else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "Unknown tab \(key)"))
        }
        self = tab
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        try c.encode(key)
    }

    init(_ tab: DeepLink.Tab) {
        switch tab {
        case .discover: self = .discover
        case .search: self = .search
        case .library: self = .library
        case .history: self = .history
        case .settings: self = .settings
        }
    }

    /// Settings keeps everything reachable, and the Library is where links, widgets,
    /// notifications and Siri open a work, so neither can be hidden.
    var canHide: Bool { self != .settings && self != .library }

    /// The tabs in the person's order, without hidden ones.
    static func arranged(order: [AppTab], hidden: Set<AppTab>) -> [AppTab] {
        var tabs: [AppTab] = []
        for tab in order + AppTab.allCases where !tabs.contains(tab) { tabs.append(tab) }
        return tabs.filter { !$0.canHide || !hidden.contains($0) }
    }
}
