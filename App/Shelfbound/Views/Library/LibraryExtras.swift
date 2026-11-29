import DownloadKit
import LibraryKit
import ShelfCore
import SwiftUI

// MARK: - Filters

/// The library's filters: each can require something, leave it out, or not care.
@MainActor
struct LibraryFilterSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        @Bindable var model = model
        let sources = Array(Set(model.library.library.map(\.key.sourceID))).sorted { model.sourceName($0) < model.sourceName($1) }
        NavigationStack {
            Form {
                Section {
                    TriStateRow(title: "Unread chapters", value: $model.settings.libraryFilters.unread)
                    TriStateRow(title: "Started", value: $model.settings.libraryFilters.started)
                    TriStateRow(title: "Finished by the author", value: $model.settings.libraryFilters.completed)
                    TriStateRow(title: "Downloaded", value: $model.settings.libraryFilters.downloaded)
                    TriStateRow(title: "Tracked", value: $model.settings.libraryFilters.tracked)
                } footer: {
                    Text("Only shows works that have it; Hide leaves them out.")
                }
                if sources.count > 1 {
                    Section("Sources") {
                        ForEach(sources, id: \.self) { id in
                            TriStateRow(title: model.sourceName(id), value: Binding(
                                get: { model.settings.libraryFilters.sources[id] ?? .any },
                                set: { model.settings.libraryFilters.sources[id] = $0 == .any ? nil : $0 }
                            ))
                        }
                    }
                }
                let trackers = TrackerKind.allCases.filter { kind in model.library.library.contains { $0.trackers?[kind.rawValue] != nil } }
                if !trackers.isEmpty {
                    Section("Trackers") {
                        ForEach(trackers, id: \.self) { kind in
                            TriStateRow(title: kind.name, value: Binding(
                                get: { model.settings.libraryFilters.trackers[kind.rawValue] ?? .any },
                                set: { model.settings.libraryFilters.trackers[kind.rawValue] = $0 == .any ? nil : $0 }
                            ))
                        }
                    }
                }
                if !model.settings.libraryFilters.isEmpty {
                    Button("Clear filters", role: .destructive) { model.settings.libraryFilters = LibraryFilters() }
                }
            }
            .navigationTitle("Filter")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
        .presentationDetents([.medium, .large])
    }
}

/// Any, Only or Hide, for one filter.
struct TriStateRow: View {
    let title: String
    @Binding var value: TriState

    var body: some View {
        LabeledContent(title) {
            Picker(title, selection: $value) {
                Text("Any").tag(TriState.any)
                Text("Only").tag(TriState.include)
                Text("Hide").tag(TriState.exclude)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(maxWidth: 190)
        }
        .accessibilityElement(children: .contain)
    }
}

// MARK: - Moving many works

/// Moves several works to other sources one at a time: each opens the usual search for
/// it, and the next one follows when it's done (or skipped).
@MainActor
struct BatchMigrateView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let keys: [WorkKey]
    let titles: [WorkKey: String]
    @State private var path: [Int] = []
    @State private var moved: Set<Int> = []
    @State private var skipped: Set<Int> = []

    init(records: [WorkRecord]) {
        keys = records.map(\.key)
        titles = Dictionary(records.map { ($0.key, $0.title) }, uniquingKeysWith: { a, _ in a })
    }

    var body: some View {
        NavigationStack(path: $path) {
            List {
                Section {
                    ForEach(Array(keys.enumerated()), id: \.offset) { index, key in
                        Button { path = [index] } label: {
                            HStack {
                                Text(titles[key] ?? "Work").foregroundStyle(.primary)
                                Spacer()
                                if moved.contains(index) {
                                    Label("Moved", systemImage: "checkmark.circle.fill").labelStyle(.iconOnly).foregroundStyle(Color.shelfAccent)
                                        .accessibilityLabel("Moved")
                                } else if skipped.contains(index) {
                                    Text("Skipped").font(.caption).foregroundStyle(.secondary)
                                }
                            }
                        }
                        .disabled(moved.contains(index))
                    }
                } footer: {
                    Text("Each work keeps its chapters read, place, shelves and notes on its new source.")
                }
            }
            .navigationTitle("Move \(keys.count) works")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button(moved.isEmpty && skipped.isEmpty ? "Start" : "Next") { openNext(after: -1) }
                        .disabled(nextIndex(after: -1) == nil)
                }
            }
            .navigationDestination(for: Int.self) { index in
                if let record = model.record(keys[index]) {
                    MigrateView(record: record) { _ in
                        moved.insert(index)
                        openNext(after: index)
                    }
                    .toolbar {
                        ToolbarItem(placement: .primaryAction) {
                            Button("Skip") {
                                skipped.insert(index)
                                openNext(after: index)
                            }
                        }
                    }
                    .navigationTitle("\(index + 1) of \(keys.count)")
                } else {
                    ContentUnavailableView("This work is gone", systemImage: "questionmark.folder")
                }
            }
        }
    }

    private func nextIndex(after index: Int) -> Int? {
        let order = Array((index + 1)..<keys.count) + Array(0..<max(0, index + 1))
        return order.first { !moved.contains($0) && !skipped.contains($0) && $0 != index }
    }

    private func openNext(after index: Int) {
        let next = nextIndex(after: index)
        // After the move screen closes itself, so the next one can be pushed.
        DispatchQueue.main.async { path = next.map { [$0] } ?? [] }
    }
}

// MARK: - New chapters

/// New chapters across the library, newest finds first, day by day. Chapters can be
/// picked to mark read or download together.
@MainActor
struct UpdatesView: View {
    @Environment(AppModel.self) private var model
    @State private var reading: ReaderRequest?
    @State private var selecting = false
    @State private var selection: Set<String> = []
    @State private var report: UpdateReport?

    struct Item: Identifiable, Hashable {
        let key: WorkKey
        let title: String
        let chapter: Chapter
        let found: Date
        var id: String { key.id + "\u{1F}" + chapter.id }
    }

    struct Day: Identifiable {
        let day: Date
        var items: [Item]
        var id: Date { day }
    }

    var body: some View {
        let days = Self.days(model.library.library)
        let all = days.flatMap(\.items)
        List {
            if let failures = model.lastReport?.failures, !failures.isEmpty {
                Section {
                    Button {
                        Task { report = await model.retryFailedUpdates() }
                    } label: {
                        Label(failures.count == 1 ? "1 work couldn't be checked. Try it again" : "\(failures.count) works couldn't be checked. Try them again",
                              systemImage: "arrow.clockwise")
                    }
                    .disabled(model.isCheckingUpdates)
                }
            }
            ForEach(days) { day in
                Section(Self.title(for: day.day)) {
                    ForEach(day.items) { item in row(item) }
                }
            }
        }
        .overlay {
            if all.isEmpty {
                ContentUnavailableView("You're all caught up", systemImage: "checkmark.circle",
                                       description: Text("Pull down to check for new chapters."))
            }
        }
        .navigationTitle("New chapters")
        .refreshable { report = await model.checkForUpdates() }
        .onAppear { model.markUpdatesSeen() }
        .fullScreenCover(item: $reading) { ReaderView(request: $0) }
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                if selecting {
                    Button("Done") { selecting = false; selection = [] }
                } else {
                    Menu {
                        Button { selecting = true } label: { Label("Select", systemImage: "checkmark.circle") }
                            .disabled(all.isEmpty)
                        Button {
                            Task { report = await model.checkForUpdates(force: true) }
                        } label: { Label("Check everything now", systemImage: "arrow.clockwise") }
                            .disabled(model.isCheckingUpdates)
                        Button { markRead(all) } label: { Label("Mark all read", systemImage: "checkmark.circle.badge.questionmark") }
                            .disabled(all.isEmpty)
                        Button { download(all) } label: { Label("Download all", systemImage: "arrow.down.circle") }
                            .disabled(all.isEmpty)
                    } label: {
                        Image(systemName: "ellipsis.circle")
                    }
                    .accessibilityLabel("More")
                }
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if selecting {
                let picked = all.filter { selection.contains($0.id) }
                HStack {
                    Button(selection.count == all.count ? "None" : "All") {
                        selection = selection.count == all.count ? [] : Set(all.map(\.id))
                    }
                    Spacer()
                    Button { markRead(picked); selecting = false; selection = [] } label: {
                        Label("Mark read", systemImage: "checkmark.circle")
                    }
                    .disabled(picked.isEmpty)
                    Spacer()
                    Button { download(picked); selecting = false; selection = [] } label: {
                        Label("Download", systemImage: "arrow.down.circle")
                    }
                    .disabled(picked.isEmpty)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
                .background(.bar)
            }
        }
        .overlay(alignment: .bottom) {
            if let report, !selecting {
                Text(report.found.isEmpty ? "No new chapters" : "\(report.found.reduce(0) { $0 + $1.newChapters.count }) new chapters")
                    .font(.footnote.weight(.semibold))
                    .padding(.horizontal, 14).padding(.vertical, 8)
                    .background(.regularMaterial, in: Capsule())
                    .padding(.bottom, 16)
                    .task {
                        UIAccessibility.post(notification: .announcement, argument: report.found.isEmpty ? "No new chapters" : "New chapters found")
                        try? await Task.sleep(nanoseconds: 2_500_000_000)
                        withAnimation { self.report = nil }
                    }
            }
        }
    }

    @ViewBuilder
    private func row(_ item: Item) -> some View {
        let record = model.record(item.key)
        let downloaded = model.downloads.isDownloaded(ChapterRef(work: item.key, chapterID: item.chapter.id))
        Button {
            if selecting {
                if selection.contains(item.id) { selection.remove(item.id) } else { selection.insert(item.id) }
            } else {
                reading = ReaderRequest(key: item.key, chapterID: item.chapter.id)
            }
        } label: {
            HStack(spacing: 12) {
                if selecting {
                    Image(systemName: selection.contains(item.id) ? "checkmark.circle.fill" : "circle")
                        .foregroundStyle(selection.contains(item.id) ? Color.shelfAccent : Color.secondary)
                        .font(.title3)
                        .accessibilityHidden(true)
                }
                if let record {
                    BadgedCover(record: record, showBadge: false, compact: true).frame(width: 36)
                        .accessibilityHidden(true)
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text(item.title).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    Text(item.chapter.title).foregroundStyle(.primary).lineLimit(2)
                }
                Spacer()
                if downloaded {
                    Image(systemName: "arrow.down.circle.fill").foregroundStyle(Color.shelfAccent).accessibilityLabel("Downloaded")
                }
                // Chapters found before finds were dated have no time to show.
                if item.found != .distantPast {
                    Text(item.found.formatted(date: .omitted, time: .shortened)).font(.caption2).foregroundStyle(.tertiary)
                }
            }
        }
        .accessibilityAddTraits(selecting && selection.contains(item.id) ? .isSelected : [])
        .swipeActions(edge: .trailing) {
            Button("Mark read") { model.markRead(item.chapter.id, in: item.key) }.tint(.shelfAccent)
        }
        .swipeActions(edge: .leading) {
            if !downloaded, !LocalBooks.isLocal(item.key) {
                Button("Download") { download([item]) }.tint(.blue)
            }
        }
    }

    private func markRead(_ items: [Item]) {
        let byWork = Dictionary(grouping: items, by: \.key)
        for (key, chapters) in byWork { model.setRead(chapters.map(\.chapter.id), in: key, true) }
        Haptics.success()
    }

    private func download(_ items: [Item]) {
        let byWork = Dictionary(grouping: items, by: \.key)
        for (key, chapters) in byWork { model.downloadChapters(chapters.map(\.chapter.id), in: key) }
    }

    /// Unread new chapters, by the day they were found, newest first.
    static func days(_ records: [WorkRecord]) -> [Day] {
        var items: [Item] = []
        for record in records where record.unreadNewCount > 0 {
            let byID = Dictionary(record.chapters.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
            for id in record.newChapterIDs where !record.isRead(id) {
                guard let chapter = byID[id] else { continue }
                let found = record.newChapterFoundAt?[id] ?? record.lastNewChapterAt ?? record.lastCheckedAt ?? .distantPast
                items.append(Item(key: record.key, title: record.title, chapter: chapter, found: found))
            }
        }
        items.sort { $0.found == $1.found ? $0.title < $1.title : $0.found > $1.found }
        let calendar = Calendar.current
        var out: [Day] = []
        for item in items {
            let day = calendar.startOfDay(for: item.found)
            if let last = out.indices.last, out[last].day == day {
                out[last].items.append(item)
            } else {
                out.append(Day(day: day, items: [item]))
            }
        }
        return out
    }

    static func title(for day: Date) -> String {
        let calendar = Calendar.current
        if day == .distantPast || calendar.startOfDay(for: .distantPast) == day { return "Earlier" }
        if calendar.isDateInToday(day) { return "Today" }
        if calendar.isDateInYesterday(day) { return "Yesterday" }
        return day.formatted(date: .complete, time: .omitted)
    }
}
