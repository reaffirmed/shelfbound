import DownloadKit
import Foundation
import LibraryKit
import ShelfCore

/// Everything on the Settings screen, saved as one value.
struct AppSettings: Codable, Equatable {
    var readerStyle = ReaderStyle()
    var maxRating: ContentRating = .mature
    /// Default direction for paged works (manga). Each work can override it.
    var pagedDirection: ReadingMode = .pagedRightToLeft
    var keepScreenAwake = true
    /// Text reader: pulling up past the end of a chapter opens the next one.
    var autoAdvance = true
    var updateInterval: UpdateInterval = .sixHours
    var badgeNewChapters = true
    var notifyNewChapters = true
    var grouping: LibraryGrouping = .fandom
    var sort: LibrarySort = .recent
    var downloads = DownloadSettings()
    /// Webtoon auto-scroll speed in points per second; 0 is off.
    var autoScrollSpeed: Double = 0
    /// Image readers: how much the pages are darkened, 0 (off) to `maxPageTint`.
    var pageDim: Double = 0
    /// Image readers: how much the pages are warmed towards amber, 0 (off) to `maxPageTint`.
    var pageWarmth: Double = 0

    // MARK: Reader

    /// Image readers: trim plain white or black page margins.
    var cropBorders = false
    /// Read works tagged Webtoon or Long Strip top to bottom, unless the work says otherwise.
    var webtoonFromTags = true
    /// Vertical reader: press and hold to scroll, sliding up or down to change speed.
    var holdToScroll = true
    /// Paged reader: turn the page every this many seconds while auto-scroll is on. 0 is off.
    var autoTurnSeconds: Double = 0
    /// Auto-scroll and auto page turns stop after this many minutes. 0 never stops.
    var autoScrollStopMinutes = 0
    var pagedTapLayout: TapLayout = .sides
    var webtoonTapLayout: TapLayout = .off
    var tapInvert: TapInvert = .none
    /// Vertical reader: space each side of the strip, as a share of the screen's width.
    var webtoonPaddingPortrait: Double = 0
    var webtoonPaddingLandscape: Double = 0
    var readerOrientation: ReaderOrientation = .free
    /// Two-page spreads: show the right-hand page on the left.
    var spreadSwap = false
    /// Two-page spreads: points between the pages.
    var spreadGap: Double = 0
    /// Extra buttons in the reader's bottom bar.
    var readerActions: [ReaderQuickAction] = []
    var readerBackground: ReaderBackground = .black
    var pageTransition: PageTransition = .slide
    var zoomEnabled = true
    var maxZoom: Double = 4
    var doubleTapZoom = true
    /// Image readers: keep the clock and battery showing.
    var showStatusBar = false
    /// Paged reader: swiping turns pages. Off turns pages by tapping only.
    var swipeToTurn = true
    var pencilAction: PencilAction = .nextPage
    /// Scroll-wheel and trackpad scrolling speed in the vertical reader, 0.5 to 3 times.
    var wheelSpeed: Double = 1
    /// Text reader: auto-scroll speed in points a second, 0 off.
    var textScrollSpeed: Double = 30
    /// Read aloud: 0...1, where 0.5 is the voice's normal pace.
    var speechRate: Double = 0.5
    /// Read aloud: a voice identifier, or nil for the system's voice for the text's language.
    var speechVoice: String?

    // MARK: Library and updates

    var updateRules = UpdateRules()
    /// Update checks also fetch each work's page, for new covers, titles and status.
    var refreshDetailsOnUpdate = false
    var libraryFilters = LibraryFilters()
    var showDownloadedBadge = false
    var showUnreadBadge = true
    var showShelfCounts = true

    // MARK: Browse

    /// Source IDs pinned to the top of Discover and searched first, in order.
    var pinnedSources: [String] = []
    /// Hosts whose "verify you're human" prompts don't pop up by themselves.
    var mutedVerificationHosts: [String] = []

    // MARK: Privacy

    var appLock = false
    var lockDelay: LockDelay = .immediately
    var hideInSwitcher = false
    var incognito = false
    var allowSharing = true

    // MARK: Look and feel

    var appTheme: AppTheme = .system
    /// Dark mode uses pure black, for OLED screens.
    var pureBlack = false
    var tabOrder: [AppTab] = AppTab.allCases
    var hiddenTabs: [AppTab] = []
    var showTabLabels = true
    var startTab: StartTab = .library
    var dateStyle: DateStyle = .relative

    // MARK: Backup and tracking

    var autoBackup: AutoBackupInterval = .off
    var keepBackups = 7
    /// Send progress to linked trackers as chapters are read.
    var trackAutomatically = true
    /// The person's own AniList and MyAnimeList app client IDs (both sites need one per app).
    var aniListClientID = ""
    var malClientID = ""

    static let maxPageTint = 0.7

    init() {}

    private enum CodingKeys: String, CodingKey {
        case readerStyle, maxRating, pagedDirection, keepScreenAwake, autoAdvance, updateInterval
        case badgeNewChapters, notifyNewChapters, grouping, sort, downloads, autoScrollSpeed
        case pageDim, pageWarmth
        case cropBorders, webtoonFromTags, holdToScroll, autoTurnSeconds, autoScrollStopMinutes
        case pagedTapLayout, webtoonTapLayout, tapInvert, webtoonPaddingPortrait, webtoonPaddingLandscape
        case readerOrientation, spreadSwap, spreadGap, readerActions, readerBackground, pageTransition
        case zoomEnabled, maxZoom, doubleTapZoom, showStatusBar, swipeToTurn, pencilAction, wheelSpeed
        case textScrollSpeed, speechRate, speechVoice
        case updateRules, refreshDetailsOnUpdate, libraryFilters, showDownloadedBadge, showUnreadBadge, showShelfCounts
        case pinnedSources, mutedVerificationHosts
        case appLock, lockDelay, hideInSwitcher, incognito, allowSharing
        case appTheme, pureBlack, tabOrder, hiddenTabs, showTabLabels, startTab, dateStyle
        case autoBackup, keepBackups, trackAutomatically, aniListClientID, malClientID
    }

    // Each field falls back to its default, so settings from older builds still load.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        func value<T: Decodable>(_ key: CodingKeys, _ fallback: T) -> T {
            (try? c.decodeIfPresent(T.self, forKey: key)) ?? fallback
        }
        let d = AppSettings()
        readerStyle = value(.readerStyle, d.readerStyle)
        maxRating = value(.maxRating, d.maxRating)
        pagedDirection = value(.pagedDirection, d.pagedDirection)
        keepScreenAwake = value(.keepScreenAwake, d.keepScreenAwake)
        autoAdvance = value(.autoAdvance, d.autoAdvance)
        updateInterval = value(.updateInterval, d.updateInterval)
        badgeNewChapters = value(.badgeNewChapters, d.badgeNewChapters)
        notifyNewChapters = value(.notifyNewChapters, d.notifyNewChapters)
        grouping = value(.grouping, d.grouping)
        sort = value(.sort, d.sort)
        downloads = value(.downloads, d.downloads)
        autoScrollSpeed = value(.autoScrollSpeed, d.autoScrollSpeed)
        pageDim = min(Self.maxPageTint, max(0, value(.pageDim, d.pageDim)))
        pageWarmth = min(Self.maxPageTint, max(0, value(.pageWarmth, d.pageWarmth)))

        cropBorders = value(.cropBorders, d.cropBorders)
        webtoonFromTags = value(.webtoonFromTags, d.webtoonFromTags)
        holdToScroll = value(.holdToScroll, d.holdToScroll)
        autoTurnSeconds = max(0, value(.autoTurnSeconds, d.autoTurnSeconds))
        autoScrollStopMinutes = max(0, value(.autoScrollStopMinutes, d.autoScrollStopMinutes))
        pagedTapLayout = value(.pagedTapLayout, d.pagedTapLayout)
        webtoonTapLayout = value(.webtoonTapLayout, d.webtoonTapLayout)
        tapInvert = value(.tapInvert, d.tapInvert)
        webtoonPaddingPortrait = min(0.3, max(0, value(.webtoonPaddingPortrait, d.webtoonPaddingPortrait)))
        webtoonPaddingLandscape = min(0.4, max(0, value(.webtoonPaddingLandscape, d.webtoonPaddingLandscape)))
        readerOrientation = value(.readerOrientation, d.readerOrientation)
        spreadSwap = value(.spreadSwap, d.spreadSwap)
        spreadGap = min(40, max(0, value(.spreadGap, d.spreadGap)))
        // Lossy, so an action a newer build added doesn't drop the rest.
        readerActions = ((try? c.decodeIfPresent([String].self, forKey: .readerActions)) ?? [])
            .compactMap(ReaderQuickAction.init(rawValue:))
        readerBackground = value(.readerBackground, d.readerBackground)
        pageTransition = value(.pageTransition, d.pageTransition)
        zoomEnabled = value(.zoomEnabled, d.zoomEnabled)
        maxZoom = min(8, max(1.5, value(.maxZoom, d.maxZoom)))
        doubleTapZoom = value(.doubleTapZoom, d.doubleTapZoom)
        showStatusBar = value(.showStatusBar, d.showStatusBar)
        swipeToTurn = value(.swipeToTurn, d.swipeToTurn)
        pencilAction = value(.pencilAction, d.pencilAction)
        wheelSpeed = min(3, max(0.5, value(.wheelSpeed, d.wheelSpeed)))
        textScrollSpeed = min(200, max(5, value(.textScrollSpeed, d.textScrollSpeed)))
        speechRate = min(1, max(0, value(.speechRate, d.speechRate)))
        speechVoice = value(.speechVoice, d.speechVoice)

        updateRules = value(.updateRules, d.updateRules)
        refreshDetailsOnUpdate = value(.refreshDetailsOnUpdate, d.refreshDetailsOnUpdate)
        libraryFilters = value(.libraryFilters, d.libraryFilters)
        showDownloadedBadge = value(.showDownloadedBadge, d.showDownloadedBadge)
        showUnreadBadge = value(.showUnreadBadge, d.showUnreadBadge)
        showShelfCounts = value(.showShelfCounts, d.showShelfCounts)

        pinnedSources = value(.pinnedSources, d.pinnedSources)
        mutedVerificationHosts = value(.mutedVerificationHosts, d.mutedVerificationHosts)

        appLock = value(.appLock, d.appLock)
        lockDelay = value(.lockDelay, d.lockDelay)
        hideInSwitcher = value(.hideInSwitcher, d.hideInSwitcher)
        incognito = value(.incognito, d.incognito)
        allowSharing = value(.allowSharing, d.allowSharing)

        appTheme = value(.appTheme, d.appTheme)
        pureBlack = value(.pureBlack, d.pureBlack)
        let order = ((try? c.decodeIfPresent([String].self, forKey: .tabOrder)) ?? []).compactMap(AppTab.init(key:))
        tabOrder = order.isEmpty ? d.tabOrder : order
        hiddenTabs = ((try? c.decodeIfPresent([String].self, forKey: .hiddenTabs)) ?? []).compactMap(AppTab.init(key:))
            .filter { $0 != .settings }
        showTabLabels = value(.showTabLabels, d.showTabLabels)
        startTab = value(.startTab, d.startTab)
        dateStyle = value(.dateStyle, d.dateStyle)

        autoBackup = value(.autoBackup, d.autoBackup)
        keepBackups = min(50, max(1, value(.keepBackups, d.keepBackups)))
        trackAutomatically = value(.trackAutomatically, d.trackAutomatically)
        aniListClientID = value(.aniListClientID, d.aniListClientID)
        malClientID = value(.malClientID, d.malClientID)
    }

    /// The tabs as the person arranged them.
    var visibleTabs: [AppTab] { AppTab.arranged(order: tabOrder, hidden: Set(hiddenTabs)) }

    /// Space each side of the webtoon strip, as a share of the width, for this screen shape.
    func webtoonPadding(landscape: Bool) -> Double { landscape ? webtoonPaddingLandscape : webtoonPaddingPortrait }
}
