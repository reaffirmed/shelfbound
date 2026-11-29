import AVFoundation
import Charts
import DownloadKit
import LibraryKit
import ShelfCore
import SwiftUI
import UniformTypeIdentifiers

// The screens behind Settings' rows: reader, library and updates, look, privacy,
// tracking, backup and sync, reading insights and storage.

// MARK: - Reader

@MainActor
struct ReaderSettingsView: View {
    @Environment(AppModel.self) private var model
    /// Listed once: asking the system for its voices is slow, and this screen redraws
    /// with every slider step.
    @State private var voices = ReadAloud.voices()

    var body: some View {
        @Bindable var model = model
        Form {
            Section {
                Picker("Background", selection: $model.settings.readerBackground) {
                    ForEach(ReaderBackground.allCases) { Text($0.label).tag($0) }
                }
                Toggle("Trim page margins", isOn: $model.settings.cropBorders)
                Picker("Turning pages", selection: $model.settings.pageTransition) {
                    ForEach(PageTransition.allCases) { Text($0.label).tag($0) }
                }
                Picker("Screen orientation", selection: $model.settings.readerOrientation) {
                    ForEach(ReaderOrientation.allCases) { Text($0.label).tag($0) }
                }
                Toggle("Show the clock and battery", isOn: $model.settings.showStatusBar)
                Toggle("Keep screen awake", isOn: $model.settings.keepScreenAwake)
            } header: {
                Text("Manga and webtoons")
            } footer: {
                Text("Trimming cuts plain white or black edges off pages; each work can change it from the reader's menu. Page curl slides instead when Reduce Motion is on.")
            }

            Section {
                Picker("Paged reader", selection: $model.settings.pagedTapLayout) {
                    ForEach(TapLayout.allCases) { Text($0.label).tag($0) }
                }
                Picker("Vertical reader", selection: $model.settings.webtoonTapLayout) {
                    ForEach(TapLayout.allCases) { Text($0.label).tag($0) }
                }
                Picker("Flip the areas", selection: $model.settings.tapInvert) {
                    ForEach(TapInvert.allCases) { Text($0.label).tag($0) }
                }
                TapZonePreview(layout: model.settings.pagedTapLayout, invert: model.settings.tapInvert)
                    .listRowInsets(EdgeInsets(top: 12, leading: 16, bottom: 12, trailing: 16))
            } header: {
                Text("Tap areas")
            } footer: {
                Text(model.settings.pagedTapLayout.summary + " Right-to-left manga mirrors the areas. With VoiceOver, swipe to turn pages.")
            }

            Section {
                Toggle("Swipe to turn pages", isOn: $model.settings.swipeToTurn)
                Toggle("Pinch to zoom", isOn: $model.settings.zoomEnabled)
                if model.settings.zoomEnabled {
                    Toggle("Double-tap to zoom", isOn: $model.settings.doubleTapZoom)
                    Stepper(value: $model.settings.maxZoom, in: 1.5...8, step: 0.5) {
                        LabeledContent("Zoom up to", value: "\(model.settings.maxZoom.formatted(.number.precision(.fractionLength(0...1))))×")
                    }
                }
                Toggle("Press and hold to scroll", isOn: $model.settings.holdToScroll)
                Picker("Apple Pencil double-tap", selection: $model.settings.pencilAction) {
                    ForEach(PencilAction.allCases) { Text($0.label).tag($0) }
                }
                LabeledContent("Mouse and trackpad speed") {
                    Slider(value: $model.settings.wheelSpeed, in: 0.5...3, step: 0.25)
                        .frame(maxWidth: 160)
                        .accessibilityValue("\(model.settings.wheelSpeed.formatted(.number.precision(.fractionLength(0...2)))) times")
                }
            } header: {
                Text("Gestures")
            } footer: {
                Text("Press and hold in the vertical reader: one finger scrolls down, two scroll up, and sliding while you hold goes faster or slower. With it off, holding a page shows its options.")
            }

            Section {
                Toggle("Read webtoons top to bottom", isOn: $model.settings.webtoonFromTags)
                PercentSlider(title: "Side space, upright", value: $model.settings.webtoonPaddingPortrait, range: 0...0.3)
                PercentSlider(title: "Side space, sideways", value: $model.settings.webtoonPaddingLandscape, range: 0...0.4)
            } header: {
                Text("Webtoons")
            } footer: {
                Text("Works tagged Webtoon, Long Strip or Manhwa open in the vertical reader unless you pick another mode for them. Side space narrows the strip, which helps on iPad and sideways.")
            }

            Section("Two pages side by side") {
                Toggle("Swap the two pages", isOn: $model.settings.spreadSwap)
                Stepper(value: $model.settings.spreadGap, in: 0...40, step: 2) {
                    LabeledContent("Gap between pages", value: "\(Int(model.settings.spreadGap)) pt")
                }
            }

            Section {
                Picker("Stop after", selection: $model.settings.autoScrollStopMinutes) {
                    Text("Never").tag(0)
                    ForEach([10, 15, 30, 45, 60, 90], id: \.self) { Text("\($0) minutes").tag($0) }
                }
                Picker("Turn pages every", selection: $model.settings.autoTurnSeconds) {
                    ForEach([5.0, 10, 15, 20, 30, 60], id: \.self) { Text("\(Int($0)) seconds").tag($0) }
                    if ![5.0, 10, 15, 20, 30, 60].contains(model.settings.autoTurnSeconds) {
                        Text("Pick in the reader").tag(model.settings.autoTurnSeconds)
                    }
                }
                Stepper(value: $model.settings.textScrollSpeed, in: 5...200, step: 5) {
                    LabeledContent("Text scrolling", value: "\(Int(model.settings.textScrollSpeed)) pt/s")
                }
            } header: {
                Text("Auto-scroll")
            } footer: {
                Text("Start auto-scroll from the reader's top bar. Stopping after a while saves the battery when you fall asleep reading.")
            }

            Section("Read aloud") {
                LabeledContent("Speed") {
                    Slider(value: $model.settings.speechRate, in: 0...1)
                        .frame(maxWidth: 180)
                        .accessibilityValue(model.settings.speechRate < 0.4 ? "Slow" : model.settings.speechRate > 0.6 ? "Fast" : "Normal")
                }
                Picker("Voice", selection: $model.settings.speechVoice) {
                    Text("For the text's language").tag(String?.none)
                    ForEach(voices, id: \.identifier) { voice in
                        Text(voice.name).tag(Optional(voice.identifier))
                    }
                }
            }

            Section {
                ForEach(ReaderQuickAction.allCases) { action in
                    Toggle(isOn: Binding(
                        get: { model.settings.readerActions.contains(action) },
                        set: { on in
                            var actions = model.settings.readerActions.filter { $0 != action }
                            if on { actions.append(action) }
                            // Kept in the list's order, so the bar matches what's shown here.
                            model.settings.readerActions = ReaderQuickAction.allCases.filter { actions.contains($0) }
                        }
                    )) {
                        Label(action.label, systemImage: action.systemImage)
                    }
                }
            } header: {
                Text("Buttons in the reader's bottom bar")
            } footer: {
                Text("A row of shortcuts above the chapter buttons.")
            }
        }
        .navigationTitle("Reader")
    }
}

/// A 0...1 share shown as a percentage.
private struct PercentSlider: View {
    let title: String
    @Binding var value: Double
    let range: ClosedRange<Double>

    var body: some View {
        LabeledContent(title) {
            HStack {
                Slider(value: $value, in: range, step: 0.02).frame(maxWidth: 140)
                Text("\(Int((value * 100).rounded()))%").monospacedDigit().frame(minWidth: 40, alignment: .trailing)
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityValue("\(Int((value * 100).rounded())) percent")
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment: value = min(range.upperBound, value + 0.02)
            case .decrement: value = max(range.lowerBound, value - 0.02)
            @unknown default: break
            }
        }
    }
}

/// The tap areas on a small page, so a layout can be seen before it's tried.
struct TapZonePreview: View {
    let layout: TapLayout
    let invert: TapInvert
    private let steps = 12

    var body: some View {
        let grid = TapZones.grid(layout, invert: invert, steps: steps)
        HStack(alignment: .center, spacing: 16) {
            VStack(spacing: 0) {
                ForEach(0..<steps, id: \.self) { row in
                    HStack(spacing: 0) {
                        ForEach(0..<steps, id: \.self) { column in
                            Rectangle().fill(color(grid[row][column]))
                        }
                    }
                }
            }
            .frame(width: 96, height: 140)
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(.separator))
            VStack(alignment: .leading, spacing: 6) {
                legend("Next", .next)
                legend("Back", .previous)
                legend("Controls", .menu)
            }
            .font(.footnote)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Tap areas: \(layout.summary)")
    }

    private func legend(_ title: String, _ action: TapAction) -> some View {
        HStack(spacing: 6) {
            RoundedRectangle(cornerRadius: 3).fill(color(action)).frame(width: 14, height: 14)
            Text(title)
        }
    }

    private func color(_ action: TapAction) -> Color {
        switch action {
        case .next: Color.shelfAccent.opacity(0.85)
        case .previous: Color.orange.opacity(0.8)
        case .menu: Color(.systemGray4)
        }
    }
}

// MARK: - Library and updates

@MainActor
struct LibrarySettingsView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model
        Form {
            Section {
                Toggle("Skip finished works", isOn: $model.settings.updateRules.skipCompleted)
                Toggle("Skip works not started", isOn: $model.settings.updateRules.skipUnstarted)
                Toggle("Skip works with unread chapters", isOn: $model.settings.updateRules.skipUnread)
                Toggle("Refresh covers and details too", isOn: $model.settings.refreshDetailsOnUpdate)
            } header: {
                Text("Checking for new chapters")
            } footer: {
                Text("Skipping saves time and requests on big libraries. Works and shelves can be skipped on their own too. \"Check everything\" in New chapters still checks them all. Refreshing details fetches each work's page as well, for new covers, titles and status.")
            }
            Section("In the library") {
                Toggle("Unread counts on covers", isOn: $model.settings.showUnreadBadge)
                Toggle("Mark downloaded works", isOn: $model.settings.showDownloadedBadge)
                Toggle("Counts next to shelves", isOn: $model.settings.showShelfCounts)
            }
        }
        .navigationTitle("Library and updates")
    }
}

// MARK: - Appearance

@MainActor
struct AppearanceSettingsView: View {
    @Environment(AppModel.self) private var model
    @State private var icon = AppIcon.current
    @State private var iconError: String?

    var body: some View {
        @Bindable var model = model
        Form {
            Section {
                Picker("Theme", selection: $model.settings.appTheme) {
                    ForEach(AppTheme.allCases) { Text($0.label).tag($0) }
                }
                Toggle("Pure black in dark mode", isOn: $model.settings.pureBlack)
            } footer: {
                Text("Pure black saves battery on OLED screens, and sheets match the screen behind them.")
            }

            Section("App icon") {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 72), spacing: 16)], spacing: 16) {
                    ForEach(AppIcon.allCases) { option in
                        Button { setIcon(option) } label: {
                            VStack(spacing: 6) {
                                Image(decorative: option.preview)
                                    .resizable()
                                    .frame(width: 60, height: 60)
                                    .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                                    .overlay {
                                        if option == icon {
                                            RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(Color.shelfAccent, lineWidth: 3)
                                        }
                                    }
                                Text(option.label).font(.caption).foregroundStyle(.primary)
                            }
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(option.label)
                        .accessibilityAddTraits(option == icon ? .isSelected : [])
                    }
                }
                .padding(.vertical, 6)
                if let iconError { Text(iconError).font(.footnote).foregroundStyle(.red) }
            }

            Section {
                NavigationLink("Arrange tabs") { ArrangeTabsView() }
                Toggle("Show tab names", isOn: $model.settings.showTabLabels)
                Picker("Open on", selection: $model.settings.startTab) {
                    ForEach(StartTab.allCases) { Text($0.label).tag($0) }
                }
            } header: {
                Text("Tabs")
            } footer: {
                Text("Without names the icons are a little easier to hit. VoiceOver still reads each tab's name.")
            }

            Section("Dates") {
                Picker("Show dates as", selection: $model.settings.dateStyle) {
                    ForEach(DateStyle.allCases) { Text($0.label).tag($0) }
                }
            }
        }
        .navigationTitle("Appearance")
    }

    private func setIcon(_ option: AppIcon) {
        guard option != icon, UIApplication.shared.supportsAlternateIcons else { return }
        UIApplication.shared.setAlternateIconName(option.alternateName) { error in
            Task { @MainActor in
                if let error { iconError = error.localizedDescription } else { icon = option; iconError = nil }
            }
        }
    }
}

/// Drag to reorder the tabs; switch one off to hide it. Settings always stays.
@MainActor
struct ArrangeTabsView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let order = AppTab.arranged(order: model.settings.tabOrder, hidden: [])
        List {
            Section {
                ForEach(order) { tab in
                    Toggle(isOn: Binding(
                        get: { !tab.canHide || !model.settings.hiddenTabs.contains(tab) },
                        set: { on in
                            var hidden = model.settings.hiddenTabs.filter { $0 != tab }
                            if !on { hidden.append(tab) }
                            model.settings.hiddenTabs = hidden
                        }
                    )) {
                        Label(tab.title, systemImage: tab.systemImage)
                    }
                    .disabled(!tab.canHide)
                }
                .onMove { from, to in
                    var tabs = order
                    tabs.move(fromOffsets: from, toOffset: to)
                    model.settings.tabOrder = tabs
                }
            } footer: {
                Text("Drag to change the order. Library and Settings always show: links, widgets and notifications open works in the Library, and Settings keeps everything else reachable.")
            }
            Button("Reset to the usual order") {
                model.settings.tabOrder = AppTab.allCases
                model.settings.hiddenTabs = []
            }
        }
        .environment(\.editMode, .constant(.active))
        .navigationTitle("Arrange tabs")
    }
}

// MARK: - Privacy

@MainActor
struct PrivacySettingsView: View {
    @Environment(AppModel.self) private var model
    @State private var lockError: String?

    var body: some View {
        @Bindable var model = model
        Form {
            Section {
                Toggle(isOn: Binding(get: { model.settings.appLock }, set: { setLock($0) })) {
                    Text("Lock with \(AppLock.methodName)")
                }
                .disabled(!AppLock.isAvailable && !model.settings.appLock)
                if model.settings.appLock {
                    Picker("Ask again", selection: $model.settings.lockDelay) {
                        ForEach(LockDelay.allCases) { Text($0.label).tag($0) }
                    }
                }
                if let lockError { Text(lockError).font(.footnote).foregroundStyle(.red) }
            } footer: {
                Text(AppLock.isAvailable
                     ? "Asks for \(AppLock.methodName) when Shelfbound opens. After a few missed tries it waits a little longer each time."
                     : "Set up a passcode in the Settings app to lock Shelfbound.")
            }
            Section {
                Toggle("Hide in the app switcher", isOn: $model.settings.hideInSwitcher)
            } footer: {
                Text("Shows the app icon instead of what you were reading when you switch apps.")
            }
            Section {
                Toggle("Incognito", isOn: $model.settings.incognito)
            } footer: {
                Text("While it's on, nothing you read is saved: no history, no places, no chapters marked read, no reading time and nothing sent to trackers. The reader shows glasses in its top bar.")
            }
            Section {
                Toggle("Sharing and saving pages", isOn: $model.settings.allowSharing)
            } footer: {
                Text("Off hides Share, Save to Photos and Copy image in the readers and the in-app browser, for a shared device.")
            }
        }
        .navigationTitle("Privacy")
    }

    /// Turning the lock on or off asks for Face ID first, so it can't be changed by
    /// someone who just picked up the phone.
    private func setLock(_ on: Bool) {
        Task {
            if await AppLock.authenticate(reason: on ? "Lock Shelfbound" : "Turn off the lock") {
                model.settings.appLock = on
                lockError = nil
            } else {
                lockError = "\(AppLock.methodName) didn't pass, so the lock didn't change."
            }
        }
    }
}

// MARK: - Tracking

@MainActor
struct TrackingSettingsView: View {
    @Environment(AppModel.self) private var model
    @State private var error: String?
    @State private var signingInMU = false
    @State private var linkResult: String?

    var body: some View {
        @Bindable var model = model
        let trackers = model.trackers
        Form {
            Section {
                ForEach(TrackerKind.allCases, id: \.self) { kind in
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(kind.name)
                            if let name = trackers.accounts[kind] {
                                Text("Signed in as \(name)").font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        Spacer()
                        if trackers.isSignedIn(kind) {
                            Button("Sign out", role: .destructive) { trackers.signOut(kind) }
                        } else {
                            Button("Sign in") { signIn(kind) }
                                .disabled(!canSignIn(kind))
                        }
                    }
                }
                if let error { Text(error).font(.footnote).foregroundStyle(.red) }
            } header: {
                Text("Accounts")
            } footer: {
                Text("Shelfbound sends a work's chapters read, status and score to the sites you link it to. Sign-ins stay in the Keychain on this device.")
            }

            Section {
                Toggle("Update as you read", isOn: $model.settings.trackAutomatically)
            } footer: {
                Text("Progress only goes up: reading an older chapter again never lowers it.")
            }

            let signedIn = TrackerKind.allCases.filter { trackers.isSignedIn($0) }
            if !signedIn.isEmpty {
                Section {
                    ForEach(signedIn, id: \.self) { kind in
                        Button("Find library works on \(kind.name)") { bulkLink(kind) }
                            .disabled(trackers.isBulkLinking)
                    }
                    if trackers.isBulkLinking {
                        ProgressView(value: Double(trackers.bulkProgress.done), total: Double(max(1, trackers.bulkProgress.total))) {
                            Text("Linking \(trackers.bulkProgress.done) of \(trackers.bulkProgress.total)")
                        }
                    }
                    if let linkResult { Text(linkResult).font(.footnote).foregroundStyle(.secondary) }
                } header: {
                    Text("Link the whole library")
                } footer: {
                    Text("Searches the site for each work that isn't linked yet and links close title matches. Check or change any link from the work's page.")
                }
            }

            Section {
                TextField("AniList client ID", text: $model.settings.aniListClientID)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                TextField("MyAnimeList client ID", text: $model.settings.malClientID)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
            } header: {
                Text("Your app keys")
            } footer: {
                Text("AniList and MyAnimeList only let apps sign in with a client ID. Make one in the site's developer settings with the redirect address shelfbound://anilist or shelfbound://myanimelist, then paste it here. MangaUpdates needs no key.")
            }
        }
        .navigationTitle("Tracking")
        .sheet(isPresented: $signingInMU) { MangaUpdatesSignIn() }
    }

    private func canSignIn(_ kind: TrackerKind) -> Bool {
        switch kind {
        case .anilist: !model.settings.aniListClientID.trimmingCharacters(in: .whitespaces).isEmpty
        case .myanimelist: !model.settings.malClientID.trimmingCharacters(in: .whitespaces).isEmpty
        case .mangaupdates: true
        }
    }

    private func signIn(_ kind: TrackerKind) {
        if kind == .mangaupdates {
            signingInMU = true
            return
        }
        Task {
            do {
                try await model.trackers.signIn(kind)
                error = nil
            } catch {
                self.error = error.readable
            }
        }
    }

    private func bulkLink(_ kind: TrackerKind) {
        let keys = model.library.library.filter { $0.trackerLinks.allSatisfy { $0.kind != kind } }.map(\.key)
        Task {
            let linked = await model.trackers.bulkLink(keys, on: kind)
            linkResult = "Linked \(linked) of \(keys.count) works on \(kind.name)."
        }
    }
}

/// MangaUpdates signs in with a user name and password, sent only to MangaUpdates.
@MainActor
private struct MangaUpdatesSignIn: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var username = ""
    @State private var password = ""
    @State private var working = false
    @State private var error: String?

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("User name", text: $username)
                        .textContentType(.username).textInputAutocapitalization(.never).autocorrectionDisabled()
                    SecureField("Password", text: $password).textContentType(.password)
                } footer: {
                    Text("Sent only to MangaUpdates, which gives back a sign-in that's kept in the Keychain. The password isn't stored.")
                }
                if let error { Text(error).foregroundStyle(.red) }
            }
            .navigationTitle("MangaUpdates")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Sign in") {
                        working = true
                        Task {
                            do {
                                try await model.trackers.signInMangaUpdates(username: username, password: password)
                                dismiss()
                            } catch {
                                self.error = error.readable
                            }
                            working = false
                        }
                    }
                    .disabled(username.isEmpty || password.isEmpty || working)
                }
            }
        }
    }
}

// MARK: - Backup and sync

/// Raw bytes as a file, for exporting backups in other apps' formats.
struct DataDocument: FileDocument {
    static var readableContentTypes: [UTType] { [.data] }
    var data: Data
    init(data: Data) { self.data = data }
    init(configuration: ReadConfiguration) throws { data = configuration.file.regularFileContents ?? Data() }
    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper { FileWrapper(regularFileWithContents: data) }
}

extension UTType {
    static let tachiyomiBackup = UTType(importedAs: "app.shelfbound.tachibk", conformingTo: .data)
}

@MainActor
struct BackupSyncSettingsView: View {
    @Environment(AppModel.self) private var model
    @State private var sync = LibrarySyncService.shared
    @State private var pickingBackupFolder = false
    @State private var pickingSyncFolder = false
    @State private var message: String?
    @State private var exportFile: DataDocument?
    @State private var exporting = false
    @State private var backups: [AutoBackup.File] = []
    @State private var restoring: AutoBackup.File?

    var body: some View {
        @Bindable var model = model
        Form {
            Section {
                Picker("Back up by itself", selection: $model.settings.autoBackup) {
                    ForEach(AutoBackupInterval.allCases) { Text($0.label).tag($0) }
                }
                Stepper(value: $model.settings.keepBackups, in: 1...50) {
                    LabeledContent("Keep the newest", value: "\(model.settings.keepBackups)")
                }
                LabeledContent("Save to", value: AutoBackup.folder.name ?? "This device")
                Button(AutoBackup.folder.isSet ? "Choose another folder" : "Choose a folder, such as in iCloud Drive") { pickingBackupFolder = true }
                if AutoBackup.folder.isSet {
                    Button("Save on this device instead") { AutoBackup.folder.clear(); refresh() }
                }
                Button("Back up now") {
                    do {
                        message = "Saved \(try AutoBackup.run(model))."
                    } catch {
                        message = error.readable
                    }
                    refresh()
                }
            } header: {
                Text("Automatic backups")
            } footer: {
                Text(backupFooter)
            }
            if !backups.isEmpty {
                Section("Backups") {
                    ForEach(backups) { file in
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(file.date.formatted(date: .abbreviated, time: .shortened))
                                Text(Int64(file.size).byteString).font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button("Restore") { restoring = file }.buttonStyle(.borderless)
                        }
                        .swipeActions {
                            Button("Delete", role: .destructive) { AutoBackup.delete(file); refresh() }
                        }
                    }
                }
            }

            Section {
                LabeledContent("Folder", value: sync.folder.name ?? "Off")
                Button(sync.isOn ? "Choose another folder" : "Choose a sync folder") { pickingSyncFolder = true }
                if sync.isOn {
                    Button {
                        Task { await sync.sync(model) }
                    } label: {
                        HStack {
                            Text("Sync now")
                            if sync.isSyncing { Spacer(); ProgressView() }
                        }
                    }
                    .disabled(sync.isSyncing)
                    if let last = sync.lastSync {
                        LabeledContent("Last synced", value: model.settings.dateStyle.string(last))
                    }
                    ForEach(sync.devices) { device in
                        LabeledContent(device.name, value: model.settings.dateStyle.string(device.updatedAt))
                    }
                    Button("Stop syncing", role: .destructive) { sync.setFolder(nil) }
                }
                if let error = sync.lastError { Text(error).font(.footnote).foregroundStyle(.red) }
            } header: {
                Text("Sync between devices")
            } footer: {
                Text("Pick the same iCloud Drive folder on each iPhone, iPad and Mac. Each keeps its copy of your library there, and syncing merges them: chapters read add up, the latest place wins, and shelves and settings for each work come along. Reading time adds up in Reading insights. Covers you picked stay on the device that picked them.")
            }

            Section {
                Button("Export a Tachiyomi or Mihon backup") {
                    do {
                        exportFile = DataDocument(data: try model.tachiyomiBackup())
                        exporting = true
                    } catch {
                        message = error.readable
                    }
                }
                NavigationLink("Import from another app") { ImportView() }
            } header: {
                Text("Other reader apps")
            } footer: {
                Text("The export has your library's works, chapters read, shelves as categories, and tracking. Works open in the other app through its own extensions for the same sites.")
            }
            if let message {
                Section { Text(message).font(.footnote).foregroundStyle(.secondary) }
            }
        }
        .navigationTitle("Backup and sync")
        .onAppear(perform: refresh)
        .fileImporter(isPresented: $pickingBackupFolder, allowedContentTypes: [.folder]) { result in
            if case let .success(url) = result {
                do { try AutoBackup.folder.save(url) } catch { message = error.readable }
                refresh()
            }
        }
        .fileImporter(isPresented: $pickingSyncFolder, allowedContentTypes: [.folder]) { result in
            if case let .success(url) = result {
                sync.setFolder(url)
                Task { await sync.sync(model) }
            }
        }
        .fileExporter(isPresented: $exporting, document: exportFile, contentType: .tachiyomiBackup,
                      defaultFilename: "Shelfbound \(Date().formatted(.iso8601.year().month().day())).tachibk") { result in
            if case let .failure(error) = result { message = error.readable }
        }
        .confirmationDialog("Restore this backup?", isPresented: Binding(get: { restoring != nil }, set: { if !$0 { restoring = nil } }),
                            titleVisibility: .visible) {
            Button("Restore") {
                guard let file = restoring else { return }
                restoring = nil
                Task {
                    do {
                        let report = await model.restore(try AutoBackup.read(file))
                        message = report.summary
                    } catch {
                        message = error.readable
                    }
                }
            }
        } message: {
            Text("Works in the backup replace the same works here; everything else stays.")
        }
    }

    private var backupFooter: String {
        var parts: [String] = []
        if let last = AutoBackup.lastBackup { parts.append("Last backup \(model.settings.dateStyle.string(last)).") }
        parts.append("Backups are made when you open Shelfbound and one is due. A folder in iCloud Drive keeps them safe if this device is lost.")
        return parts.joined(separator: " ")
    }

    private func refresh() {
        backups = AutoBackup.files()
    }
}

// MARK: - Reading insights

@MainActor
struct InsightsView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let insights = ReadingInsights(model.allReadingLogs)
        List {
            Section {
                HStack(spacing: 12) {
                    StatTile(title: "Today", value: Self.duration(insights.today.seconds))
                    StatTile(title: "This week", value: Self.duration(insights.week.seconds))
                    StatTile(title: "This month", value: Self.duration(insights.month.seconds))
                }
                .listRowInsets(EdgeInsets(top: 12, leading: 12, bottom: 12, trailing: 12))
                LabeledContent("Days in a row", value: "\(insights.currentStreak)")
                LabeledContent("Longest run", value: "\(insights.longestStreak) days")
            }

            Section {
                Chart(insights.lastThirtyDays) { point in
                    BarMark(x: .value("Day", point.date, unit: .day), y: .value("Minutes", point.minutes))
                        .foregroundStyle(Color.shelfAccent)
                        .cornerRadius(2)
                }
                .chartYAxisLabel("Minutes")
                .frame(height: 180)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("Minutes read each day for the last 30 days")
                .accessibilityValue(chartSummary(insights))
            } header: {
                Text("Last 30 days")
            }

            Section("All time") {
                LabeledContent("Time reading", value: Self.duration(insights.allTime.seconds))
                LabeledContent("Chapters finished", value: insights.allTime.chapters.formatted())
                if insights.allTime.words > 0 { LabeledContent("Words", value: insights.allTime.words.formatted()) }
                if insights.allTime.pages > 0 { LabeledContent("Pages", value: insights.allTime.pages.formatted()) }
                LabeledContent("Days with reading", value: insights.allTime.days.formatted())
            }

            if !insights.topWorks.isEmpty {
                Section("Most read") {
                    ForEach(Array(insights.topWorks.prefix(10).enumerated()), id: \.offset) { _, entry in
                        LabeledContent(model.library.records[entry.id]?.title ?? "A removed work", value: Self.duration(entry.seconds))
                    }
                }
            }
        }
        .overlay {
            if insights.allTime.seconds < 1 {
                ContentUnavailableView("No reading yet", systemImage: "chart.bar",
                                       description: Text("Time spent in the reader shows up here. Incognito reading isn't counted."))
            }
        }
        .navigationTitle("Reading insights")
    }

    private func chartSummary(_ insights: ReadingInsights) -> String {
        let total = insights.lastThirtyDays.reduce(0) { $0 + $1.minutes }
        let active = insights.lastThirtyDays.filter { $0.minutes > 0 }.count
        let best = insights.lastThirtyDays.max { $0.minutes < $1.minutes }
        var text = "\(Int(total.rounded())) minutes over \(active) days."
        if let best, best.minutes > 0 {
            text += " Most on \(best.date.formatted(date: .abbreviated, time: .omitted)), \(Int(best.minutes.rounded())) minutes."
        }
        return text
    }

    static func duration(_ seconds: Double) -> String {
        let minutes = Int((seconds / 60).rounded())
        if minutes < 60 { return "\(minutes) min" }
        return "\(minutes / 60) h \(minutes % 60) min"
    }
}

private struct StatTile: View {
    let title: String
    let value: String

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            Text(value).font(.headline.monospacedDigit()).minimumScaleFactor(0.7).lineLimit(1)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(10)
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .accessibilityElement(children: .combine)
    }
}

// MARK: - Storage

@MainActor
struct StorageView: View {
    @Environment(AppModel.self) private var model
    @State private var cacheBytes = ImageLoader.shared.diskCacheBytes
    @State private var backupBytes = 0
    @State private var confirmingClear = false
    @State private var confirmingDeleteRead = false

    var body: some View {
        List {
            Section {
                LabeledContent("Downloads", value: model.downloads.totalBytes.byteString)
                LabeledContent("Picture cache", value: Int64(cacheBytes).byteString)
                LabeledContent("Automatic backups", value: Int64(backupBytes).byteString)
            } footer: {
                Text("The picture cache holds covers and pages seen recently, so they show at once. iOS can clear it when space runs low.")
            }
            Section {
                NavigationLink("Manage downloads") { DownloadsView() }
                Button("Delete downloads of read chapters") { confirmingDeleteRead = true }
                    .disabled(model.downloads.totalBytes == 0)
                Button("Clear the picture cache", role: .destructive) { confirmingClear = true }
                    .disabled(cacheBytes == 0)
                NavigationLink("Automatic backups") { BackupSyncSettingsView() }
            }
        }
        .navigationTitle("Storage")
        .onAppear(perform: refresh)
        .confirmationDialog("Clear the picture cache?", isPresented: $confirmingClear, titleVisibility: .visible) {
            Button("Clear", role: .destructive) {
                ImageLoader.shared.clearCaches()
                refresh()
            }
        } message: {
            Text("Covers and pages load again from the sites as you scroll. Downloads stay.")
        }
        .confirmationDialog("Delete downloads of read chapters?", isPresented: $confirmingDeleteRead, titleVisibility: .visible) {
            Button("Delete", role: .destructive) { model.deleteReadDownloads() }
        }
    }

    private func refresh() {
        cacheBytes = ImageLoader.shared.diskCacheBytes
        backupBytes = AutoBackup.files().reduce(0) { $0 + $1.size }
    }
}

// MARK: - Screens opened by links

/// A screen a `shelfbound://` link or a notification opened over the current tab.
@MainActor
struct AppScreenView: View {
    @Environment(\.dismiss) private var dismiss
    let screen: AppScreen

    var body: some View {
        Group {
            switch screen {
            case .updates: UpdatesView()
            case .downloads: DownloadsView()
            case .insights: InsightsView()
            case .storage: StorageView()
            }
        }
        .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() } } }
    }
}

/// A Tachiyomi or Mihon backup opened from Files: shows what's in it, then imports.
@MainActor
struct BackupFileImportView: View {
    @Environment(\.dismiss) private var dismiss
    let file: URL

    var body: some View {
        ImportView(preloaded: file)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Close") { dismiss() } } }
    }
}
