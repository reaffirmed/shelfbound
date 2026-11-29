import BackgroundTasks
import ShelfCore
import SwiftUI
import UIKit
import UserNotifications

final class AppDelegate: NSObject, UIApplicationDelegate, UNUserNotificationCenterDelegate {
    /// The reader's orientation lock (Settings > Reader). Everything else turns freely.
    @MainActor static var orientationLock: UIInterfaceOrientationMask = .all

    func application(_ application: UIApplication, supportedInterfaceOrientationsFor window: UIWindow?) -> UIInterfaceOrientationMask {
        MainActor.assumeIsolated { Self.orientationLock }
    }

    func application(_ application: UIApplication, didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        BackgroundWork.register()
        UNUserNotificationCenter.current().delegate = self
        Notifications.registerCategories()
        return true
    }

    /// iOS relaunches the app in the background when page downloads finish.
    func application(_ application: UIApplication, handleEventsForBackgroundURLSession identifier: String, completionHandler: @escaping () -> Void) {
        Task { @MainActor in
            AppModel.shared.transfer.handleEvents(forSession: identifier, completion: completionHandler)
        }
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
        [.banner, .list, .sound]
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse) async {
        let userInfo = response.notification.request.content.userInfo
        let key = Notifications.workKey(from: userInfo)
        let chapters = Notifications.chapterIDs(from: userInfo)
        let showDownloads = userInfo["opens"] as? String == "downloads"
        let action = response.actionIdentifier
        await MainActor.run {
            let model = AppModel.shared
            switch action {
            case Notifications.markReadAction:
                // From the Lock Screen or Apple Watch, without opening the app.
                if let key { model.markNewChaptersRead(chapters, in: key) }
            case Notifications.downloadAction:
                if let key { model.downloadChapters(chapters, in: key) }
            default:
                if showDownloads { model.pendingShowDownloads = true } else { model.pendingOpen = key }
            }
        }
    }
}

@main
@MainActor
struct ShelfboundApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @State private var model = AppModel.shared
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            RootView()
                .environment(model)
                .tint(.shelfAccent)
                .onOpenURL { model.handle(url: $0) }
        }
        .commands { ShelfboundCommands(model: model) }
        .onChange(of: scenePhase) { _, phase in
            switch phase {
            case .active:
                // Away longer than the lock's delay: ask again.
                if model.settings.appLock, let away = model.backgroundedAt,
                   Date().timeIntervalSince(away) >= TimeInterval(model.settings.lockDelay.rawValue) {
                    model.isLocked = true
                }
                model.backgroundedAt = nil
                model.checkOnOpenIfDue()
                model.backUpIfDue()
                model.syncNow()
                Task { await model.downloadManager.start() }
            case .background:
                model.backgroundedAt = Date()
                if model.settings.appLock, model.settings.lockDelay == .immediately { model.isLocked = true }
                model.saveNow(wait: true)
                model.syncNow()
                BackgroundWork.scheduleRefresh(interval: model.settings.updateInterval)
                if !model.downloads.jobs.isEmpty { BackgroundWork.scheduleCatchUp() }
            default:
                break
            }
        }
    }
}

/// Keeps the reader turned the way Settings > Reader asks, and lets the rest of the app turn.
@MainActor
enum OrientationLock {
    static func set(_ mask: UIInterfaceOrientationMask) {
        guard AppDelegate.orientationLock != mask else { return }
        AppDelegate.orientationLock = mask
        for scene in UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }) {
            for window in scene.windows { window.rootViewController?.setNeedsUpdateOfSupportedInterfaceOrientations() }
            if mask != .all { scene.requestGeometryUpdate(.iOS(interfaceOrientations: mask)) { _ in } }
        }
    }
}

/// The tabs, in the order they show by default: Discover, Search, Library, History, Settings.
enum AppTab: Hashable, CaseIterable {
    case discover, search, library, history, settings

    var title: String {
        switch self {
        case .discover: "Discover"
        case .search: "Search"
        case .library: "Library"
        case .history: "History"
        case .settings: "Settings"
        }
    }

    var systemImage: String {
        switch self {
        case .discover: "book"
        case .search: "magnifyingglass"
        case .library: "bookmark"
        case .history: "clock"
        case .settings: "gearshape"
        }
    }
}

/// Tabs on iPhone and in compact iPad windows; a sidebar when the window is wide
/// (full-screen iPad, the larger side of Split View, and the Mac).
@MainActor
struct RootView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.scenePhase) private var scenePhase
    /// Sidebar items opened so far. They stay alive when another is picked, so each keeps
    /// its place and its pushed screens, as tabs do.
    @State private var opened: Set<AppTab> = []

    var body: some View {
        @Bindable var model = model
        Group {
            if sizeClass == .regular { sidebar } else { tabs }
        }
        .onAppear {
            AppearanceController.apply(model.settings)
            keepSelectionVisible()
            updateCover(scenePhase)
        }
        .onChange(of: model.selectedTab) { _, tab in model.tabChanged(tab) }
        .onChange(of: model.settings.visibleTabs) { _, _ in keepSelectionVisible() }
        .onChange(of: scenePhase) { _, phase in updateCover(phase) }
        .onChange(of: model.isLocked) { _, _ in updateCover(scenePhase) }
        .onChange(of: model.settings.hideInSwitcher) { _, _ in updateCover(scenePhase) }
        .sheet(item: $model.pendingScreen) { screen in
            NavigationStack { AppScreenView(screen: screen) }
        }
        .sheet(item: $model.pendingBrowse) { link in
            InAppBrowser(link: link)
        }
        .sheet(isPresented: Binding(get: { model.pendingImportFile != nil }, set: { if !$0 { model.pendingImportFile = nil } })) {
            if let file = model.pendingImportFile {
                NavigationStack { BackupFileImportView(file: file) }
            }
        }
        .alert("Something went wrong", isPresented: $model.showingError, presenting: model.lastError) { _ in
            Button("OK", role: .cancel) {}
        } message: { Text($0) }
        .sheet(item: $model.pendingRepoLink) { link in
            NavigationStack { AddRepoView(initialURL: link.url) }
        }
        .onChange(of: model.pendingOpen) { _, key in
            if key != nil { model.selectedTab = .library }
        }
        .onChange(of: model.pendingContinue) { _, key in
            if key != nil { model.selectedTab = .library }
        }
        .onChange(of: model.pendingShowDownloads) { _, show in
            if show { model.selectedTab = .settings }
        }
    }

    private var badge: Int { model.settings.badgeNewChapters ? model.library.newChapterCount : 0 }

    /// A hidden tab can't stay selected (it may have been the start tab, or a link's).
    private func keepSelectionVisible() {
        let visible = model.settings.visibleTabs
        if !visible.contains(model.selectedTab), let first = visible.first { model.selectedTab = first }
    }

    /// The lock screen and the app switcher cover sit in a window above everything,
    /// sheets and the reader included.
    private func updateCover(_ phase: ScenePhase) {
        SecurityOverlay.update(locked: model.isLocked, cover: model.settings.hideInSwitcher && phase != .active, model: model)
    }

    private var tabs: some View {
        @Bindable var model = model
        return TabView(selection: $model.selectedTab) {
            ForEach(model.settings.visibleTabs, id: \.self) { tab in
                screen(for: tab)
                    .tabItem { Label(tab.title, systemImage: tab.systemImage) }
                    .tag(tab)
                    .badge(tab == .library ? badge : 0)
            }
        }
        .tint(Color.shelfAccent)
    }

    @ViewBuilder
    private func screen(for tab: AppTab) -> some View {
        switch tab {
        case .discover: BrowseView(mode: .discover)
        case .search: BrowseView(mode: .search)
        case .library: LibraryView()
        case .history: HistoryView()
        case .settings: SettingsView(showBrowse: { model.selectedTab = .discover })
        }
    }

    private var sidebar: some View {
        NavigationSplitView {
            List(selection: Binding<AppTab?>(get: { model.selectedTab }, set: { if let tab = $0 { model.selectedTab = tab } })) {
                ForEach(model.settings.visibleTabs, id: \.self) { tab in
                    Label(tab.title, systemImage: tab.systemImage).badge(tab == .library ? badge : 0).tag(tab)
                }
            }
            .navigationTitle("Shelfbound")
            .navigationSplitViewColumnWidth(min: 180, ideal: 220, max: 280)
        } detail: {
            ZStack {
                ForEach(model.settings.visibleTabs.filter { opened.contains($0) || $0 == model.selectedTab }, id: \.self) { tab in
                    let showing = tab == model.selectedTab
                    screen(for: tab)
                        .opacity(showing ? 1 : 0)
                        .allowsHitTesting(showing)
                        .accessibilityHidden(!showing)
                }
            }
            .onAppear { opened.insert(model.selectedTab) }
            .onChange(of: model.selectedTab) { _, tab in opened.insert(tab) }
        }
    }
}

/// Menu bar commands on the Mac and the keyboard shortcut list on iPad.
struct ShelfboundCommands: Commands {
    let model: AppModel

    var body: some Commands {
        CommandMenu("Library") {
            Button("Check for New Chapters") { Task { await model.checkForUpdates() } }
                .keyboardShortcut("r")
            Divider()
            // Numbered in the order the tabs show.
            ForEach(Array(model.settings.visibleTabs.prefix(9).enumerated()), id: \.element) { index, tab in
                Button(tab.title) { model.selectedTab = tab }
                    .keyboardShortcut(KeyEquivalent(Character("\(index + 1)")))
            }
        }
    }
}
