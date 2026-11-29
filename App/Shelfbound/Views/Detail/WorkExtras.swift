import LibraryKit
import Photos
import PhotosUI
import ShelfCore
import SwiftUI

// The work page's extra sheets: scanlation groups, the note, the cover, and tracking.

// MARK: - Groups

/// Which group's copy of each chapter to read: drag to set the order of preference,
/// switch a group off to hide its chapters, or show every group's copy.
@MainActor
struct ChapterGroupsSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let key: WorkKey

    var body: some View {
        let record = model.record(key)
        let counts = ChapterOrder.groupCounts(record?.chapters ?? [])
        let settings = record?.settings
        let hidden = Set(settings?.hiddenGroups ?? [])
        let order = Self.ordered(counts.map(\.group), priority: settings?.groupOrder ?? [])
        let countFor = Dictionary(counts.map { ($0.group, $0.count) }, uniquingKeysWith: { a, _ in a })
        NavigationStack {
            List {
                Section {
                    ForEach(order, id: \.self) { group in
                        Toggle(isOn: Binding(
                            get: { !hidden.contains(group) },
                            set: { on in setHidden(group, !on) }
                        )) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(group)
                                Text(countFor[group] == 1 ? "1 chapter" : "\(countFor[group] ?? 0) chapters")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                    .onMove { from, to in
                        var groups = order
                        groups.move(fromOffsets: from, toOffset: to)
                        model.changeRecord(key) { $0.settings.groupPriority = groups }
                    }
                } footer: {
                    Text("When several groups posted the same chapter, the highest one here is read. Hidden groups' chapters leave the list, unless no other group has that chapter.")
                }
                Section {
                    Toggle("Show every group's copy", isOn: Binding(
                        get: { settings?.showAllGroups ?? false },
                        set: { on in model.changeRecord(key) { $0.settings.showAllGroups = on ? true : nil } }
                    ))
                } footer: {
                    Text("Lists each group's version of a chapter, one after another.")
                }
            }
            .environment(\.editMode, .constant(.active))
            .navigationTitle("Scanlation groups")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
    }

    /// The person's order first, then the rest by how many chapters each has.
    static func ordered(_ groups: [String], priority: [String]) -> [String] {
        let known = Set(groups)
        var out = priority.filter { known.contains($0) }
        for group in groups where !out.contains(group) { out.append(group) }
        return out
    }

    private func setHidden(_ group: String, _ hide: Bool) {
        model.changeRecord(key) { record in
            var hidden = record.settings.hiddenGroups ?? []
            hidden.removeAll { $0 == group }
            if hide { hidden.append(group) }
            record.settings.hiddenGroups = hidden.isEmpty ? nil : hidden
        }
    }
}

// MARK: - Note

@MainActor
struct WorkNoteEditor: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let key: WorkKey
    @State private var text = ""
    @FocusState private var focused: Bool

    var body: some View {
        NavigationStack {
            TextEditor(text: $text)
                .focused($focused)
                .padding(.horizontal, 12)
                .accessibilityLabel("Note")
                .overlay(alignment: .topLeading) {
                    if text.isEmpty {
                        Text("Where you left off, what to remember, who recommended it…")
                            .foregroundStyle(.tertiary)
                            .padding(.horizontal, 17).padding(.vertical, 8)
                            .allowsHitTesting(false)
                    }
                }
                .navigationTitle("Note")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Save") {
                            model.setNote(text, for: key)
                            dismiss()
                        }
                    }
                }
        }
        .onAppear {
            text = model.record(key)?.note ?? ""
            focused = true
        }
        .presentationDetents([.medium, .large])
    }
}

// MARK: - Cover

/// The cover, big: pinch to zoom, save or share it, or pick another picture for it.
@MainActor
struct CoverViewer: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let key: WorkKey
    @State private var image: UIImage?
    @State private var data: Data?
    @State private var picked: PhotosPickerItem?
    @State private var note: String?
    @State private var scale: CGFloat = 1

    var body: some View {
        let record = model.record(key)
        NavigationStack {
            ZStack {
                Color.black.ignoresSafeArea()
                if let image {
                    Image(uiImage: image)
                        .resizable()
                        .scaledToFit()
                        .scaleEffect(scale)
                        .gesture(MagnificationGesture()
                            .onChanged { scale = min(4, max(1, $0)) }
                            .onEnded { _ in withAnimation(.spring) { scale = 1 } })
                        .accessibilityLabel("Cover of \(record?.title ?? "the work")")
                } else {
                    ProgressView().tint(.white)
                }
                if let note {
                    Text(note)
                        .font(.footnote).foregroundStyle(.white)
                        .padding(.horizontal, 14).padding(.vertical, 8)
                        .background(Capsule().fill(.black.opacity(0.7)))
                        .frame(maxHeight: .infinity, alignment: .bottom)
                        .padding(.bottom, 24)
                }
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() } }
                ToolbarItemGroup(placement: .bottomBar) {
                    if model.settings.allowSharing, let image {
                        ShareLink(item: Image(uiImage: image), preview: SharePreview(record?.title ?? "Cover", image: Image(uiImage: image))) {
                            Label("Share", systemImage: "square.and.arrow.up")
                        }
                        Spacer()
                        Button { Task { await save() } } label: { Label("Save to Photos", systemImage: "square.and.arrow.down") }
                        Spacer()
                    }
                    PhotosPicker(selection: $picked, matching: .images) {
                        Label("Choose a cover", systemImage: "photo.badge.plus")
                    }
                    if record?.customCover != nil {
                        Spacer()
                        Button {
                            model.clearCustomCover(for: key)
                            Task { await load() }
                            show("Back to the site's cover")
                        } label: { Label("Use the site's cover", systemImage: "arrow.uturn.backward") }
                    }
                }
            }
            .toolbarBackground(.visible, for: .bottomBar)
        }
        .environment(\.colorScheme, .dark)
        .task { await load() }
        .onChange(of: picked) { _, item in
            guard let item else { return }
            Task {
                if let data = try? await item.loadTransferable(type: Data.self), model.setCustomCover(data, for: key) {
                    show("Cover changed")
                    await load()
                } else {
                    show("That picture couldn't be used")
                }
                picked = nil
            }
        }
    }

    private func load() async {
        guard let url = model.record(key)?.coverURL else { return }
        let bytes: Data?
        if url.isFileURL {
            bytes = try? Data(contentsOf: url)
        } else {
            bytes = try? await ImageLoader.shared.originalData(ImagePage(url: url))
        }
        if let bytes, let decoded = UIImage(data: bytes) {
            data = bytes
            image = decoded
        }
    }

    private func save() async {
        guard let data else { return }
        let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        guard status == .authorized || status == .limited else {
            show("Allow Shelfbound to add photos in the Settings app")
            return
        }
        do {
            try await PHPhotoLibrary.shared().performChanges {
                PHAssetCreationRequest.forAsset().addResource(with: .photo, data: data, options: nil)
            }
            show("Saved to Photos")
        } catch {
            show("Couldn't save to Photos")
        }
    }

    private func show(_ message: String) {
        withAnimation { note = message }
        UIAccessibility.post(notification: .announcement, argument: message)
        Task {
            try? await Task.sleep(nanoseconds: 2_500_000_000)
            withAnimation { if note == message { note = nil } }
        }
    }
}

// MARK: - Tracking

/// A work's entries on AniList, MyAnimeList and MangaUpdates: find and link it, then
/// set its status, chapters read and score.
@MainActor
struct WorkTrackingSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let key: WorkKey

    var body: some View {
        let trackers = model.trackers
        let signedIn = TrackerKind.allCases.filter { trackers.isSignedIn($0) }
        NavigationStack {
            List {
                if signedIn.isEmpty {
                    ContentUnavailableView {
                        Label("No trackers signed in", systemImage: "chart.line.uptrend.xyaxis")
                    } description: {
                        Text("Sign in to AniList, MyAnimeList or MangaUpdates in Settings > Tracking.")
                    }
                }
                ForEach(signedIn, id: \.self) { kind in
                    Section(kind.name) {
                        if let link = model.record(key)?.trackers?[kind.rawValue] {
                            TrackerEntryEditor(key: key, kind: kind, link: link)
                        } else {
                            NavigationLink("Find it on \(kind.name)") { TrackerSearchView(key: key, kind: kind) }
                        }
                    }
                }
            }
            .navigationTitle("Tracking")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
    }
}

@MainActor
private struct TrackerEntryEditor: View {
    @Environment(AppModel.self) private var model
    let key: WorkKey
    let kind: TrackerKind
    let link: TrackerLink
    @State private var error: String?

    var body: some View {
        Group {
            if let url = link.url {
                Link(destination: url) { Label(link.title, systemImage: "arrow.up.right.square") }
            } else {
                Text(link.title)
            }
            Picker("Status", selection: Binding(get: { link.status }, set: { status in send(status: status) })) {
                ForEach(TrackStatus.allCases) { Text($0.label).tag($0) }
            }
            Stepper(value: Binding(get: { link.progress }, set: { send(progress: $0) }), in: 0...Double(max(link.total ?? 9999, Int(link.progress)))) {
                LabeledContent("Chapters read", value: link.total.map { "\(Int(link.progress)) of \($0)" } ?? "\(Int(link.progress))")
            }
            Picker("Score", selection: Binding(get: { link.score ?? 0 }, set: { send(score: $0 == 0 ? .some(nil) : .some($0)) })) {
                Text("No score").tag(0.0)
                ForEach(1...10, id: \.self) { Text("\($0)").tag(Double($0)) }
            }
            if let error { Text(error).font(.footnote).foregroundStyle(.red) }
            Button("Unlink", role: .destructive) { model.trackers.unlink(key, from: kind) }
        }
    }

    private func send(status: TrackStatus? = nil, score: Double?? = nil, progress: Double? = nil) {
        Task {
            do {
                try await model.trackers.update(key, kind: kind, status: status, score: score, progress: progress)
                error = nil
            } catch {
                self.error = error.readable
            }
        }
    }
}

@MainActor
private struct TrackerSearchView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let key: WorkKey
    let kind: TrackerKind
    @State private var query = ""
    @State private var results: [TrackerSearchResult] = []
    @State private var searching = false
    @State private var error: String?

    var body: some View {
        List {
            if let error { Text(error).foregroundStyle(.red) }
            ForEach(results) { result in
                Button {
                    Task {
                        do {
                            try await model.trackers.link(key, to: result, on: kind)
                            dismiss()
                        } catch {
                            self.error = error.readable
                        }
                    }
                } label: {
                    HStack(spacing: 12) {
                        if let cover = result.coverURL {
                            RemoteImage(url: cover, width: 40) { Color(.systemGray5) }
                                .frame(width: 40, height: 58)
                                .clipShape(RoundedRectangle(cornerRadius: 4))
                        }
                        VStack(alignment: .leading, spacing: 2) {
                            Text(result.title).foregroundStyle(.primary)
                            let details = [result.detail, result.chapters.map { "\($0) chapters" }].compactMap { $0 }
                            if !details.isEmpty { Text(details.joined(separator: " · ")).font(.caption).foregroundStyle(.secondary) }
                        }
                    }
                }
            }
        }
        .overlay {
            if searching { ProgressView() }
            else if results.isEmpty, !query.isEmpty { ContentUnavailableView.search(text: query) }
        }
        .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always))
        .onSubmit(of: .search) { Task { await search() } }
        .navigationTitle(kind.name)
        .task {
            if query.isEmpty, let title = model.record(key)?.title {
                query = title
                await search()
            }
        }
    }

    private func search() async {
        searching = true
        defer { searching = false }
        do {
            results = try await model.trackers.search(kind, query)
            error = nil
        } catch {
            self.error = error.readable
        }
    }
}

// MARK: - Chapter selection

/// The bar under a chapter list while chapters are selected.
@MainActor
struct ChapterSelectionBar: View {
    @Environment(AppModel.self) private var model
    let record: WorkRecord
    /// Chapters as listed, for select all, invert and ranges.
    let listed: [Chapter]
    @Binding var selection: Set<String>
    let done: () -> Void

    var body: some View {
        let ids = listed.map(\.id).filter { selection.contains($0) }
        VStack(spacing: 8) {
            HStack {
                Button("All") { selection = Set(listed.map(\.id)) }
                Button("Invert") { selection = Set(listed.map(\.id)).subtracting(selection) }
                Button("Fill range") { fillRange() }
                    .disabled(ids.count < 2)
                    .accessibilityHint("Selects every chapter between the first and last selected")
                Spacer()
                Text("\(selection.count) selected").font(.footnote.monospacedDigit()).foregroundStyle(.secondary)
                Button("Done", action: done).fontWeight(.semibold)
            }
            HStack(spacing: 0) {
                action("Read", "checkmark.circle") { model.setRead(ids, in: record.key, true) }
                action("Unread", "circle") { model.setRead(ids, in: record.key, false) }
                if !LocalBooks.isLocal(record.key) {
                    action("Download", "arrow.down.circle") {
                        let chosen = Set(ids)
                        model.download(record.chapters.filter { chosen.contains($0.id) }, of: record)
                    }
                    action("Delete", "trash") { model.deleteDownloads(ids, in: record.key) }
                }
            }
            .disabled(ids.isEmpty)
        }
        .font(.subheadline)
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(.bar)
    }

    private func action(_ title: String, _ icon: String, _ run: @escaping () -> Void) -> some View {
        Button {
            run()
            Haptics.light()
            UIAccessibility.post(notification: .announcement, argument: "\(title): \(selection.count) chapters")
            done()
        } label: {
            VStack(spacing: 2) {
                Image(systemName: icon)
                Text(title).font(.caption)
            }
            .frame(maxWidth: .infinity, minHeight: 44)
        }
    }

    /// Everything between the first and last selected chapter, as listed.
    private func fillRange() {
        let indices = listed.indices.filter { selection.contains(listed[$0].id) }
        guard let first = indices.first, let last = indices.last else { return }
        for i in first...last { selection.insert(listed[i].id) }
    }
}
