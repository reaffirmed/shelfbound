import LibraryKit
import Photos
import ShelfCore
import SwiftUI
import UIKit
import VisionKit

// Pieces shared by the readers: page options, quick actions, reading time, orientation.

/// A page someone long-pressed (or picked from the menu), for its options.
struct PageActionTarget: Identifiable {
    let page: ImagePage
    let chapterID: String
    /// The page's number in its chapter, from 0.
    let index: Int
    var id: String { "\(chapterID)#\(index)" }
}

/// A page's options: copy or save it, select or copy its text, use it as the cover, and
/// (in two-page spreads) show it on its own.
@MainActor
struct PageActionsSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let key: WorkKey
    let target: PageActionTarget
    /// In a two-page spread: whether the page shows alone now, and how to change that.
    var single: (isSingle: Bool, toggle: () -> Void)?
    var openInWeb: () -> Void = {}

    @State private var image: UIImage?
    @State private var data: Data?
    @State private var loadFailed = false
    @State private var analysis: ImageAnalysis?
    @State private var analyzing = false
    @State private var note: String?

    var body: some View {
        NavigationStack {
            List {
                Section {
                    preview
                        .frame(maxWidth: .infinity)
                        .frame(height: 280)
                        .listRowInsets(EdgeInsets())
                        .listRowBackground(Color.clear)
                } footer: {
                    if analysis?.hasResults(for: .text) == true {
                        Text("Touch and hold the words on the page to select them.")
                    }
                }
                if let note {
                    Section { Label(note, systemImage: "checkmark.circle").foregroundStyle(.secondary) }
                }
                Section {
                    if model.settings.allowSharing, let image {
                        Button { copyImage(image) } label: { Label("Copy image", systemImage: "doc.on.doc") }
                        Button { Task { await saveToPhotos() } } label: { Label("Save to Photos", systemImage: "square.and.arrow.down") }
                        ShareLink(item: Image(uiImage: image), preview: SharePreview(pageName, image: Image(uiImage: image))) {
                            Label("Share", systemImage: "square.and.arrow.up")
                        }
                    }
                    if ImageAnalyzer.isSupported, image != nil {
                        Button { copyText() } label: { Label("Copy the page's text", systemImage: "text.viewfinder") }
                            .disabled(analyzing)
                    }
                    if data != nil {
                        Button { useAsCover() } label: { Label("Use as the cover", systemImage: "photo.on.rectangle") }
                    }
                }
                Section {
                    if let single {
                        Button {
                            single.toggle()
                            dismiss()
                        } label: {
                            Label(single.isSingle ? "Pair with the page beside it" : "Show this page on its own",
                                  systemImage: single.isSingle ? "book" : "rectangle.portrait")
                        }
                    }
                    Button {
                        dismiss()
                        openInWeb()
                    } label: { Label("Open in web view", systemImage: "safari") }
                }
            }
            .navigationTitle(pageName)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
        .presentationDetents([.medium, .large])
        .task { await load() }
    }

    private var pageName: String { "Page \(target.index + 1)" }

    @ViewBuilder
    private var preview: some View {
        if let image {
            LiveTextImage(image: image, analysis: analysis)
                .accessibilityLabel(pageName)
        } else if loadFailed {
            ContentUnavailableView("This page didn't load", systemImage: "photo.badge.exclamationmark",
                                   description: Text("Open it in the web view, or try again later."))
        } else {
            ProgressView().accessibilityLabel("Loading the page")
        }
    }

    private func load() async {
        do {
            let bytes = try await ImageLoader.shared.originalData(target.page)
            guard let decoded = UIImage(data: bytes) else { throw URLError(.cannotDecodeContentData) }
            data = bytes
            image = decoded
        } catch {
            loadFailed = true
            return
        }
        guard ImageAnalyzer.isSupported, let image else { return }
        analyzing = true
        defer { analyzing = false }
        let configuration = ImageAnalyzer.Configuration([.text])
        analysis = try? await ImageAnalyzer().analyze(image, configuration: configuration)
    }

    private func copyImage(_ image: UIImage) {
        UIPasteboard.general.image = image
        done("Copied")
    }

    private func copyText() {
        let text = analysis?.transcript.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !text.isEmpty else {
            done("No text found on this page")
            return
        }
        UIPasteboard.general.string = text
        done("Copied the page's text")
    }

    private func saveToPhotos() async {
        guard let data else { return }
        let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        guard status == .authorized || status == .limited else {
            done("Shelfbound can't add to Photos. Allow it in the Settings app.")
            return
        }
        do {
            try await PHPhotoLibrary.shared().performChanges {
                PHAssetCreationRequest.forAsset().addResource(with: .photo, data: data, options: nil)
            }
            done("Saved to Photos")
        } catch {
            done("Couldn't save to Photos")
        }
    }

    private func useAsCover() {
        guard let data else { return }
        done(model.setCustomCover(data, for: key) ? "Now the work's cover" : "Couldn't use this page")
    }

    private func done(_ message: String) {
        Haptics.light()
        withAnimation { note = message }
        UIAccessibility.post(notification: .announcement, argument: message)
    }
}

/// A page with Live Text: words on it can be selected, copied and looked up.
struct LiveTextImage: UIViewRepresentable {
    let image: UIImage
    let analysis: ImageAnalysis?

    func makeUIView(context: Context) -> UIImageView {
        let view = UIImageView(image: image)
        view.contentMode = .scaleAspectFit
        view.isUserInteractionEnabled = true
        view.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        view.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
        if ImageAnalyzer.isSupported {
            let interaction = ImageAnalysisInteraction()
            interaction.preferredInteractionTypes = .automatic
            view.addInteraction(interaction)
        }
        return view
    }

    func updateUIView(_ view: UIImageView, context: Context) {
        if view.image !== image { view.image = image }
        guard ImageAnalyzer.isSupported,
              let interaction = view.interactions.compactMap({ $0 as? ImageAnalysisInteraction }).first else { return }
        // Set once when it arrives; setting it again would drop a selection in progress.
        if (interaction.analysis == nil) != (analysis == nil) { interaction.analysis = analysis }
    }
}

/// The buttons the person added to the reader's bottom bar (Settings > Reader).
@MainActor
struct ReaderQuickActions: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let key: WorkKey
    let chapterID: String
    @Binding var showingChapters: Bool

    var body: some View {
        let actions = model.settings.readerActions.filter(isAvailable)
        if !actions.isEmpty {
            HStack(spacing: 0) {
                ForEach(actions) { action in
                    button(for: action).frame(maxWidth: .infinity)
                }
            }
            .font(.system(size: 17))
        }
    }

    private var context: ReaderContext { ReaderContext(model: model, key: key) }
    private var ref: ChapterRef { ChapterRef(work: key, chapterID: chapterID) }

    private func isAvailable(_ action: ReaderQuickAction) -> Bool {
        switch action {
        case .share: model.settings.allowSharing && context.record?.work?.url != nil
        case .download, .deleteDownload: !LocalBooks.isLocal(key)
        default: true
        }
    }

    @ViewBuilder
    private func button(for action: ReaderQuickAction) -> some View {
        switch action {
        case .share:
            if let url = context.record?.work?.url {
                ShareLink(item: url) { icon(action) }.accessibilityLabel(action.label)
            }
        case .download:
            let downloaded = model.downloads.isDownloaded(ref)
            Button {
                model.downloadChapters([chapterID], in: key)
                announce("Downloading this chapter")
            } label: { icon(action, systemImage: downloaded ? "arrow.down.circle.fill" : nil) }
                .disabled(downloaded)
                .accessibilityLabel(downloaded ? "Downloaded" : action.label)
        case .deleteDownload:
            Button {
                let ref = ref
                Task { await model.downloadManager.delete(ref) }
                announce("Download deleted")
            } label: { icon(action) }
                .disabled(!model.downloads.isDownloaded(ref))
                .accessibilityLabel(action.label)
        case .markPreviousRead:
            Button {
                guard let previous = context.neighbour(of: chapterID, -1) else { return }
                model.markReadThrough(previous.id, in: key)
                announce("Earlier chapters marked read")
            } label: { icon(action) }
                .disabled(context.index(of: chapterID) == 0)
                .accessibilityLabel(action.label)
        case .chapterList:
            Button { showingChapters = true } label: { icon(action) }.accessibilityLabel(action.label)
        case .bookmarkPage:
            Button {
                UIPasteboard.general.url = DeepLink.read(key, chapterID: chapterID).url
                announce("Link copied")
            } label: { icon(action) }
                .accessibilityLabel(action.label)
        case .close:
            Button { dismiss() } label: { icon(action) }.accessibilityLabel(action.label)
        }
    }

    private func icon(_ action: ReaderQuickAction, systemImage: String? = nil) -> some View {
        Image(systemName: systemImage ?? action.systemImage).frame(minWidth: 44, minHeight: 36)
    }

    private func announce(_ message: String) {
        Haptics.light()
        UIAccessibility.post(notification: .announcement, argument: message)
    }
}

/// Counts reading time for Reading insights: time with the reader open and the app in
/// front while the place keeps moving, or while something scrolls or reads by itself.
/// Two minutes on one page still counts; longer is someone who put the phone down.
struct ReadingClock<Activity: Equatable>: ViewModifier {
    @Environment(AppModel.self) private var model
    @Environment(\.scenePhase) private var scenePhase
    let key: WorkKey
    let activity: Activity
    var running = false
    @State private var lastActivity = Date()
    @State private var isRunning = false

    func body(content: Content) -> some View {
        content
            .onAppear { isRunning = running }
            .onChange(of: running) { _, value in isRunning = value }
            .onChange(of: activity) { _, _ in lastActivity = Date() }
            .task(id: scenePhase == .active) {
                guard scenePhase == .active else { return }
                lastActivity = Date()
                var last = Date()
                while !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: 15_000_000_000)
                    guard !Task.isCancelled else { break }
                    let now = Date()
                    if isRunning || now.timeIntervalSince(lastActivity) < 120 {
                        model.logReadingTime(now.timeIntervalSince(last), for: key)
                    }
                    last = now
                }
            }
    }
}

extension View {
    func readingClock<Activity: Equatable>(_ key: WorkKey, activity: Activity, running: Bool = false) -> some View {
        modifier(ReadingClock(key: key, activity: activity, running: running))
    }

    /// Turns the screen the way Settings > Reader asks while the reader is open.
    func readerOrientation(_ orientation: ReaderOrientation) -> some View {
        onAppear { OrientationLock.set(orientation.mask) }
            .onChange(of: orientation) { _, value in OrientationLock.set(value.mask) }
            .onDisappear { OrientationLock.set(.all) }
    }

    /// Stops auto-scroll or auto page turns after the minutes set in Settings > Reader.
    func autoStop(_ running: Binding<Bool>, minutes: Int) -> some View {
        task(id: running.wrappedValue) {
            guard running.wrappedValue, minutes > 0 else { return }
            try? await Task.sleep(nanoseconds: UInt64(minutes) * 60 * 1_000_000_000)
            guard !Task.isCancelled else { return }
            running.wrappedValue = false
            UIAccessibility.post(notification: .announcement, argument: "Auto-scroll stopped")
        }
    }
}

/// In the reader's top bar while incognito is on.
struct IncognitoBadge: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        if model.settings.incognito {
            Image(systemName: "eyeglasses")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
                .accessibilityLabel("Incognito. What you read isn't saved.")
        }
    }
}
