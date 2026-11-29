import DownloadKit
import LibraryKit
import RepoKit
import ShelfCore
import SwiftUI

/// A work's page: AO3-style tags and stats for fics, cover and reading mode for comics,
/// and the chapter list with new, read and downloaded marks.
@MainActor
struct WorkDetailView: View {
    @Environment(AppModel.self) private var model
    let route: WorkRoute

    @State private var loading = false
    @State private var error: String?
    @State private var verifying: VerificationRequest?
    @State private var migrating = false
    @State private var showingStyle = false
    @Environment(\.dismiss) private var dismiss
    @State private var reading: ReaderRequest?
    @State private var showingGlossary = false
    @State private var showingHighlights = false
    @State private var showingTranslation = false
    @State private var translatingSummary = false
    @State private var busyAction: WorkAction?
    /// The source's search filters, so tags it can search by become links.
    @State private var searchFilters: [SearchFilter] = []
    @State private var tagSearch: TagSearchRoute?
    @State private var deleting: WorkRecord?
    @State private var author: AuthorRoute?
    @State private var seriesRoute: SeriesRoute?
    @State private var showingGroups = false
    @State private var editingNote = false
    @State private var showingCover = false
    @State private var showingTracking = false
    @State private var browsing: BrowserLink?
    /// Chapters picked in the list, while selecting.
    @State private var selecting = false
    @State private var selection: Set<String> = []
    @State private var chapterQuery = ""

    private var key: WorkKey { route.key }
    private var record: WorkRecord? { model.record(key) }
    /// An EPUB, PDF or CBZ the person imported, rather than a work from a source.
    private var isLocal: Bool { LocalBooks.isLocal(key) }

    var body: some View {
        ScrollViewReader { proxy in
            page(proxy)
        }
        .navigationTitle(record?.title ?? route.summary.title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { toolbar }
        .refreshable { await load() }
        .task {
            model.ensureRecord(key, summary: route.summary)
            async let filters: Void = loadFilters()
            await load()
            await filters
        }
        .fullScreenCover(item: $reading) { ReaderView(request: $0) }
        .navigationDestination(item: $tagSearch) {
            SourceSearchView(source: $0.source, initialValues: $0.values, title: $0.title)
        }
        .navigationDestination(item: $author) { AuthorView(route: $0) }
        .navigationDestination(item: $seriesRoute) { SeriesView(route: $0) }
        .browserVerification($verifying)
        .modifier(DeleteLocalFileDialog(record: $deleting, onDelete: { dismiss() }))
        .sheet(isPresented: $showingStyle) {
            ReaderStyleSheet(key: key).presentationDetents([.medium, .large])
        }
        .sheet(isPresented: $showingTranslation) {
            NavigationStack { TranslationSettingsSheet(key: key) }.presentationDetents([.medium, .large])
        }
        .sheet(isPresented: $migrating) {
            if let record {
                NavigationStack {
                    MigrateView(record: record) { newKey in
                        // This page is for the old source; open the work where it lives now.
                        dismiss()
                        model.pendingOpen = newKey
                    }
                }
            }
        }
        .onChange(of: model.verifiedCount) { _, _ in
            if error != nil { Task { await load() } }
        }
        .sheet(isPresented: $showingGlossary) {
            NavigationStack { GlossaryView(key: key) }
        }
        .sheet(isPresented: $showingHighlights) {
            NavigationStack { HighlightsView(key: key) }
        }
        .sheet(isPresented: $showingGroups) { ChapterGroupsSheet(key: key) }
        .sheet(isPresented: $editingNote) { WorkNoteEditor(key: key) }
        .sheet(isPresented: $showingTracking) { WorkTrackingSheet(key: key) }
        .sheet(item: $browsing) { InAppBrowser(link: $0) }
        .fullScreenCover(isPresented: $showingCover) { CoverViewer(key: key) }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if selecting, let record {
                ChapterSelectionBar(record: record, listed: listedChapters(record), selection: $selection) {
                    withAnimation { selecting = false }
                    selection = []
                }
                .transition(.move(edge: .bottom))
            }
        }
    }

    /// The page itself. What the work is (stats, tags, summary) comes before the reading
    /// options, which are set once and then left alone.
    private func page(_ proxy: ScrollViewProxy) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                header
                actions
                accountActions
                if let record, record.unreadNewCount > 0, record.inLibrary {
                    Text(record.unreadNewCount == 1 ? "1 new chapter since you last read." : "\(record.unreadNewCount) new chapters since you last read.")
                        .font(.footnote).foregroundStyle(.secondary)
                        .padding(.horizontal, 20).padding(.top, 8)
                }
                if let error {
                    Label(error, systemImage: "exclamationmark.triangle")
                        .font(.footnote).foregroundStyle(Color.shelfWarning)
                        .padding(.horizontal, 20).padding(.top, 10)
                }
                stats
                if let record, record.isTracked || record.note != nil { yours(record) }
                if let work = record?.work { series(work) }
                tags
                summary
                if let record { readingOptions(record) }
                chapterList(proxy)
            }
            .padding(.bottom, 40)
        }
    }

    private func load() async {
        loading = true
        defer { loading = false }
        do {
            try await model.refreshWork(key, summary: route.summary)
            error = nil
        } catch {
            // Offline with downloads still works from what's saved.
            self.error = record?.chapters.isEmpty == false ? "Showing saved info. \(error.readable)" : error.readable
            // Opening a work is the person's own action, so ask for the site's check right away.
            if let request = model.verificationToShow(for: error) { verifying = request }
        }
    }

    // MARK: Header

    private var header: some View {
        let format = record?.format ?? model.format(for: route.summary, sourceID: key.sourceID)
        let fandom = record.map { LibraryLayout.fandom(of: $0) } ?? route.summary.fandoms?.first
        return HStack(alignment: .top, spacing: 16) {
            if !format.isText {
                Button { showingCover = true } label: {
                    CoverView(title: record?.title ?? route.summary.title, format: format, url: record?.coverURL ?? route.summary.coverURL)
                        .frame(width: 110)
                }
                .buttonStyle(.plain)
                .disabled(record == nil)
                .accessibilityLabel("Cover")
                .accessibilityHint("Shows the cover full size, to save, share or change it")
            }
            VStack(alignment: .leading, spacing: 6) {
                Text([format.label, fandom].compactMap { $0 }.joined(separator: " · ").uppercased())
                    .font(.caption.weight(.bold)).tracking(0.8).foregroundStyle(Color.shelfAccent)
                Text(record?.title ?? route.summary.title)
                    .font(.system(.title, design: format.isText ? .serif : .default).weight(.bold))
                    .fixedSize(horizontal: false, vertical: true)
                let authors = record?.authors ?? route.summary.authors
                if !authors.isEmpty {
                    if isLocal {
                        Text("by " + authors.joined(separator: ", ")).font(.subheadline).foregroundStyle(.secondary)
                    } else {
                        // Each name opens that author's other works.
                        FlowLayout(spacing: 5) {
                            Text("by").foregroundStyle(.secondary)
                            ForEach(Array(authors.prefix(6).enumerated()), id: \.offset) { index, name in
                                Button { author = AuthorRoute(sourceID: key.sourceID, name: name) } label: {
                                    Text(index < min(authors.count, 6) - 1 ? name + "," : name)
                                }
                                .buttonStyle(.plain)
                                .foregroundStyle(Color.shelfAccent)
                                .accessibilityLabel(name)
                                .accessibilityHint("Shows other works by this author")
                                .accessibilityIdentifier("work.author")
                            }
                        }
                        .font(.subheadline)
                    }
                }
                statusChips
            }
        }
        .padding(.horizontal, 20)
        .padding(.top, 8)
    }

    @ViewBuilder
    private var statusChips: some View {
        let work = record?.work
        FlowLayout(spacing: 6) {
            if let rating = work?.rating ?? route.summary.rating { Chip(text: shortRating(rating), style: .rating) }
            if let warnings = work?.warnings, let first = warnings.first {
                Chip(text: warnings.count > 1 ? "\(first) +\(warnings.count - 1)" : first, style: .warning, systemImage: "exclamationmark.triangle.fill")
            }
            if let categories = work?.categories, !categories.isEmpty { Chip(text: categories.joined(separator: ", "), style: .category) }
            if let status = statusText { Chip(text: status, style: .outline) }
            if let language = work?.originalLanguage { Chip(text: "From " + language, style: .outline) }
        }
        .padding(.top, 4)
    }

    private var statusText: String? {
        let work = record?.work
        let count = work?.chapterCount ?? route.summary.chapterCount
        switch (work?.status, count) {
        case let (status?, count?): return "\(status) · \(count)"
        case let (status?, nil): return status
        case let (nil, count?): return count.hasSuffix("?") ? "In progress · \(count)" : count
        default: return nil
        }
    }

    private func shortRating(_ rating: String) -> String {
        switch rating {
        case "General Audiences": "General"
        case "Teen And Up Audiences": "Teen"
        default: rating
        }
    }

    // MARK: Actions

    @ViewBuilder
    private var actions: some View {
        if let record {
            HStack(spacing: 10) {
                Button {
                    if let chapter = record.continueChapter { reading = ReaderRequest(key: key, chapterID: chapter.id) }
                } label: {
                    Label(readLabel(record), systemImage: "book")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .disabled(record.chapters.isEmpty)

                if !isLocal { DownloadMenu(record: record) }
            }
            .controlSize(.large)
            .padding(.horizontal, 20)
            .padding(.top, 18)
        }
    }

    /// Mark for Later, subscribe and kudos, when the person is signed in to the work's site.
    @ViewBuilder
    private var accountActions: some View {
        if let state = record?.work?.account, model.isSignedIn(key.sourceID),
           model.manifest(for: key.sourceID)?.has(.account) == true {
            HStack(spacing: 8) {
                if let later = state.markedForLater {
                    accountButton(.markedForLater, on: later,
                                  title: later ? "Marked for Later" : "Mark for Later",
                                  icon: later ? "bookmark.fill" : "bookmark")
                }
                if let subscribed = state.subscribed {
                    accountButton(.subscribed, on: subscribed,
                                  title: subscribed ? "Subscribed" : "Subscribe",
                                  icon: subscribed ? "bell.fill" : "bell")
                }
                let kudos = state.kudos ?? false
                accountButton(.kudos, on: kudos, title: kudos ? "Kudos left" : "Kudos",
                              icon: kudos ? "heart.fill" : "heart")
                    .disabled(kudos)
            }
            .controlSize(.small)
            .padding(.horizontal, 20)
            .padding(.top, 10)
        }
    }

    private func accountButton(_ action: WorkAction, on: Bool, title: String, icon: String) -> some View {
        Button {
            Task { await perform(action, !on) }
        } label: {
            if busyAction == action {
                ProgressView().frame(maxWidth: .infinity)
            } else {
                Label(title, systemImage: icon).lineLimit(1).minimumScaleFactor(0.8).frame(maxWidth: .infinity)
            }
        }
        .buttonStyle(.bordered)
        .tint(on ? Color.shelfAccent : nil)
        .disabled(busyAction != nil)
        .accessibilityIdentifier("work.account.\(action.rawValue)")
    }

    private func perform(_ action: WorkAction, _ value: Bool) async {
        busyAction = action
        defer { busyAction = nil }
        do {
            try await model.setWorkState(key, action, value)
        } catch {
            self.error = error.readable
            if let request = model.verificationToShow(for: error) { verifying = request }
        }
    }

    private func readLabel(_ record: WorkRecord) -> String {
        guard let next = record.continueChapter else { return loading ? "Loading..." : "No chapters" }
        let index = (record.readingOrder.firstIndex { $0.id == next.id } ?? 0) + 1
        if record.position == nil { return "Start reading" }
        return "Read ch. \(index)"
    }

    // MARK: Stats, series, tags

    @ViewBuilder
    private var stats: some View {
        let work = record?.work
        let raw: [(String, String)?] = [
            (work?.wordCount ?? route.summary.wordCount).map { ($0.grouped, "Words") },
            (work?.chapterCount ?? route.summary.chapterCount).map { ($0, "Chapters") },
            (work?.kudos ?? route.summary.kudos).map { ($0.grouped, "Kudos") },
            work?.bookmarks.map { ($0.grouped, "Bookmarks") },
            work?.hits.map { ($0.grouped, "Hits") },
            (work?.updatedAt ?? route.summary.updatedAt).map { ($0.formatted(.dateTime.month(.abbreviated).day()), "Updated") },
        ]
        let items = raw.compactMap { $0 }
        if !items.isEmpty {
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 1), count: 3), spacing: 1) {
                ForEach(items, id: \.1) { item in
                    VStack(spacing: 2) {
                        Text(item.0).font(.headline.monospacedDigit()).lineLimit(1).minimumScaleFactor(0.7)
                        Text(item.1).font(.caption2).foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 10)
                    .background(Color(.secondarySystemGroupedBackground))
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            .padding(.horizontal, 20)
            .padding(.top, 18)
        }
    }

    @ViewBuilder
    private func series(_ work: Work) -> some View {
        if let parts = work.series, !parts.isEmpty {
            // Sources that can list a series open it here; the others link to the site.
            let listable = !isLocal && model.canListSeries(key.sourceID)
            VStack(alignment: .leading, spacing: 10) {
                ForEach(parts, id: \.title) { part in
                    let label = HStack {
                        Image(systemName: "square.stack.3d.up").foregroundStyle(Color.shelfAccent)
                        if let n = part.part {
                            Text("Part \(n) of ").foregroundColor(.secondary) + Text(part.title).bold()
                        } else {
                            Text(part.title).bold()
                        }
                        Spacer()
                    }
                    if listable, let id = part.id {
                        Button {
                            seriesRoute = SeriesRoute(sourceID: key.sourceID, id: id, title: part.title, url: part.url)
                        } label: {
                            HStack {
                                label
                                Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(.tertiary)
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .font(.subheadline)
                        .accessibilityHint("Shows the works in this series")
                        .accessibilityIdentifier("work.series")
                    } else {
                        HStack {
                            label
                            if let url = part.url {
                                Link(destination: url) { Image(systemName: "arrow.up.right.square") }
                                    .accessibilityLabel("Open series in browser")
                            }
                        }
                        .font(.subheadline)
                    }
                }
            }
            .padding(12)
            .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color(.secondarySystemGroupedBackground)))
            .padding(.horizontal, 20)
            .padding(.top, 14)
        }
    }

    @ViewBuilder
    private func readingOptions(_ record: WorkRecord) -> some View {
        let groups = ChapterOrder.groups(record.chapters)
        Group {
            SectionHeader(title: record.format.isText ? "Reading" : "Reading mode")
            VStack(spacing: 12) {
                if !record.format.isText {
                    Picker("Reading mode", selection: Binding(
                        get: { model.readingMode(record) },
                        set: { mode in model.updateRecord(key) { $0.settings.readingMode = mode } }
                    )) {
                        ForEach([ReadingMode.pagedRightToLeft, .pagedLeftToRight, .vertical]) { Text($0.label).tag($0) }
                    }
                    .pickerStyle(.segmented)
                }
                if groups.count > 1 {
                    Button {
                        showingGroups = true
                    } label: {
                        HStack {
                            Label(record.format.isText ? "Translation groups" : "Scanlation groups", systemImage: "person.3")
                            Spacer()
                            Text(groupSummary(record, groups: groups)).foregroundStyle(.secondary).lineLimit(1)
                        }
                    }
                }
                if record.format.isText {
                    Button {
                        showingStyle = true
                    } label: {
                        HStack {
                            Label("Text style", systemImage: "textformat")
                            Spacer()
                            Text(record.settings.readerStyle == nil ? "Same as other works" : "Its own")
                                .foregroundStyle(.secondary)
                        }
                    }
                    if let translators = record.work?.translators, !translators.isEmpty {
                        LabeledContent("Translated by", value: translators.joined(separator: ", ")).font(.subheadline)
                    }
                    if ChapterTranslation.isAvailable {
                        Button {
                            showingTranslation = true
                        } label: {
                            HStack {
                                Label("Translate chapters", systemImage: "translate")
                                Spacer()
                                Text(record.settings.translateTo.map(TranslationSettingsSheet.name) ?? "Off")
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                    Toggle("Skip translator notes", isOn: Binding(
                        get: { record.settings.skipNotes },
                        set: { value in model.updateRecord(key) { $0.settings.skipNotes = value } }
                    ))
                    Button {
                        showingGlossary = true
                    } label: {
                        HStack {
                            Label("Glossary", systemImage: "character.book.closed")
                            Spacer()
                            Text("\(record.glossary.count) terms").foregroundStyle(.secondary)
                        }
                    }
                    Button {
                        showingHighlights = true
                    } label: {
                        HStack {
                            Label("Highlights and notes", systemImage: "highlighter")
                            Spacer()
                            Text("\(record.highlights?.count ?? 0)").foregroundStyle(.secondary)
                        }
                    }
                }
            }
            .padding(.horizontal, 20)
        }
    }

    private func groupSummary(_ record: WorkRecord, groups: [String]) -> String {
        let hidden = record.settings.hiddenGroups?.count ?? 0
        if record.settings.showAllGroups == true { return "All \(groups.count)" }
        let first = record.settings.groupOrder.first { groups.contains($0) } ?? groups[0]
        return hidden > 0 ? "\(first), \(hidden) hidden" : first
    }

    /// The person's own things about the work: the note and tracking.
    private func yours(_ record: WorkRecord) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            if let note = record.note {
                Button { editingNote = true } label: {
                    Label { Text(note).multilineTextAlignment(.leading).foregroundStyle(.primary) } icon: { Image(systemName: "note.text") }
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .buttonStyle(.plain)
                .accessibilityHint("Edits the note")
            }
            if record.isTracked {
                Button { showingTracking = true } label: {
                    Label {
                        Text(record.trackerLinks.map { link in
                            "\(link.kind?.name ?? link.tracker): \(link.status.label), \(Int(link.progress))"
                        }.joined(separator: " · "))
                    } icon: { Image(systemName: "chart.line.uptrend.xyaxis") }
                    .font(.subheadline)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(14)
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .padding(.horizontal, 20)
        .padding(.top, 14)
    }

    /// The chapters the list shows: in the chosen order, narrowed by the search.
    private func listedChapters(_ record: WorkRecord) -> [Chapter] {
        let order = record.readingOrder
        let chapters = record.settings.chaptersNewestFirst ?? false ? Array(order.reversed()) : order
        let query = chapterQuery.trimmingCharacters(in: .whitespaces)
        guard !query.isEmpty else { return chapters }
        let numbers = Dictionary(order.enumerated().map { ($0.element.id, $0.offset + 1) }, uniquingKeysWith: { first, _ in first })
        return chapters.filter { chapter in
            chapter.title.localizedCaseInsensitiveContains(query)
                || (chapter.group?.localizedCaseInsensitiveContains(query) ?? false)
                || numbers[chapter.id].map { String($0) == query } ?? false
        }
    }

    @ViewBuilder
    private var tags: some View {
        if let work = record?.work {
            let allRows: [(String, [String], ChipStyle, String)] = [
                ("Rating", work.rating.map { [$0] } ?? [], .rating, "rating"),
                ("Warnings", work.warnings ?? [], .warning, "warnings"),
                ("Category", work.categories ?? [], .category, "categories"),
                ("Fandom", work.fandoms ?? [], .plain, "fandoms"),
                ("Relationships", work.relationships ?? [], .ship, "relationships"),
                ("Characters", work.characters ?? [], .plain, "characters"),
                ("Additional", work.tags ?? [], .free, "tags"),
                ("Language", work.language.map { [$0] } ?? [], .outline, "language"),
            ]
            let rows = allRows.filter { !$0.1.isEmpty }
            if !rows.isEmpty {
                SectionHeader(title: "Tags")
                VStack(alignment: .leading, spacing: 12) {
                    ForEach(rows, id: \.0) { row in
                        VStack(alignment: .leading, spacing: 6) {
                            Text(row.0).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                            FlowLayout(spacing: 6) {
                                ForEach(row.1, id: \.self) { tagChip($0, style: row.2, field: row.3) }
                            }
                        }
                    }
                }
                .padding(.horizontal, 20)
            }
        }
    }

    /// A tag the source can search by opens that search; holding it offers to search
    /// without it instead. Other tags are plain chips.
    @ViewBuilder
    private func tagChip(_ tag: String, style: ChipStyle, field: String) -> some View {
        let source = model.installed.first { $0.id == key.sourceID }
        if let source, let values = TagSearch.values(for: tag, field: field, in: searchFilters) {
            let without = TagSearch.values(for: tag, field: field, in: searchFilters, exclude: true)
            Button { tagSearch = TagSearchRoute(source: source, values: values, title: tag) } label: {
                Chip(text: tag, style: style)
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("work.tag")
            .accessibilityHint("Searches \(source.manifest.name) for this tag")
            .contextMenu {
                Button { tagSearch = TagSearchRoute(source: source, values: values, title: tag) } label: {
                    Label("Search for \(tag)", systemImage: "magnifyingglass")
                }
                if let without {
                    Button { tagSearch = TagSearchRoute(source: source, values: without, title: "Without \(tag)") } label: {
                        Label("Search without \(tag)", systemImage: "minus.circle")
                    }
                }
                Button { UIPasteboard.general.string = tag } label: { Label("Copy", systemImage: "doc.on.doc") }
            }
        } else {
            Chip(text: tag, style: style)
        }
    }

    private func loadFilters() async {
        guard searchFilters.isEmpty, let runtime = try? model.runtime(for: key.sourceID) else { return }
        searchFilters = (try? await runtime.getFilters()) ?? []
    }

    @ViewBuilder
    private var summary: some View {
        let text = (record?.work?.summaryHTML ?? route.summary.blurb)?.strippingHTML
        if let text, !text.isEmpty {
            if SystemTranslation.isAvailable {
                SectionHeader(title: "Summary") {
                    Button("Translate") { translatingSummary = true }.font(.subheadline)
                }
            } else {
                SectionHeader(title: "Summary")
            }
            Text(text)
                .font(.system(.body, design: .serif))
                .padding(.horizontal, 20)
                .textSelection(.enabled)
                .modifier(SystemTranslation(isPresented: $translatingSummary, text: text))
        }
    }

    // MARK: Chapters

    /// The order is remembered per work, and "Current" scrolls to the chapter being read,
    /// which on a long series is a long way down (or up).
    @ViewBuilder
    private func chapterList(_ proxy: ScrollViewProxy) -> some View {
        let newestFirst = record?.settings.chaptersNewestFirst ?? false
        SectionHeader(title: "Chapters", subtitle: record.map { "\($0.readingOrder.count) chapters" }) {
            HStack(spacing: 16) {
                if let current = record?.position?.chapterID, !selecting {
                    Button("Current") {
                        withAnimation { proxy.scrollTo(current, anchor: .center) }
                    }
                    .accessibilityLabel("Jump to the current chapter")
                }
                if record?.readingOrder.isEmpty == false {
                    Button(selecting ? "Done" : "Select") {
                        withAnimation { selecting.toggle() }
                        selection = []
                    }
                    .accessibilityHint(selecting ? "" : "Pick chapters to mark read, download or delete together")
                }
                Button {
                    model.updateRecord(key) { $0.settings.chaptersNewestFirst = !newestFirst }
                } label: {
                    Label(newestFirst ? "Newest first" : "Oldest first", systemImage: "arrow.up.arrow.down")
                }
                .accessibilityHint("Changes the order of the chapter list")
            }
            .font(.subheadline)
        }
        if let record {
            let order = record.readingOrder
            let chapters = listedChapters(record)
            let groups = ChapterOrder.groups(record.chapters)
            // Each chapter's number, looked up once instead of searching the list per row.
            let numbers = Dictionary(order.enumerated().map { ($0.element.id, $0.offset + 1) }, uniquingKeysWith: { first, _ in first })
            let failed = model.downloads.failedJobs.filter { $0.ref.work == key }
            if order.count > 20 {
                HStack {
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary).accessibilityHidden(true)
                    TextField("Find a chapter by title or number", text: $chapterQuery)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .submitLabel(.search)
                    if !chapterQuery.isEmpty {
                        Button { chapterQuery = "" } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary) }
                            .accessibilityLabel("Clear")
                    }
                }
                .padding(10)
                .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .padding(.horizontal, 20)
                .padding(.bottom, 10)
            }
            if !failed.isEmpty {
                Button {
                    Task { await model.retryFailedDownloads() }
                } label: {
                    Label(failed.count == 1 ? "1 download failed. Try again" : "\(failed.count) downloads failed. Try them again",
                          systemImage: "arrow.clockwise")
                        .font(.subheadline)
                }
                .padding(.horizontal, 20)
                .padding(.bottom, 10)
            }
            LazyVStack(spacing: 0) {
                if chapters.isEmpty && loading { ProgressView().padding() }
                if chapters.isEmpty, !chapterQuery.isEmpty {
                    Text("No chapters match “\(chapterQuery)”.").font(.subheadline).foregroundStyle(.secondary).padding()
                }
                ForEach(chapters) { chapter in
                    ChapterRow(record: record, chapter: chapter, number: numbers[chapter.id] ?? 0, showGroup: groups.count > 1,
                               selected: selecting ? selection.contains(chapter.id) : nil) {
                        if selecting {
                            if selection.contains(chapter.id) { selection.remove(chapter.id) } else { selection.insert(chapter.id) }
                        } else {
                            reading = ReaderRequest(key: key, chapterID: chapter.id)
                        }
                    }
                    .id(chapter.id)
                    Divider().padding(.leading, 56)
                }
            }
            .background(Color(.secondarySystemGroupedBackground))
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            .padding(.horizontal, 20)
        }
    }

    // MARK: Toolbar

    @ToolbarContentBuilder
    private var toolbar: some ToolbarContent {
        ToolbarItemGroup(placement: .primaryAction) {
            if let record, isLocal {
                Menu {
                    Button {
                        if let last = record.readingOrder.last { model.markReadThrough(last.id, in: key) }
                    } label: {
                        Label("Mark all as read", systemImage: "checkmark.circle")
                    }
                    Button(role: .destructive) { deleting = record } label: {
                        Label("Delete from device", systemImage: "trash")
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
                .accessibilityLabel("More")
            } else if let record {
                // Not a heart: on AO3 works the Kudos button below is one.
                Button {
                    model.toggleLibrary(key)
                    Haptics.light()
                } label: {
                    Image(systemName: record.inLibrary ? "checkmark.circle.fill" : "plus.circle")
                }
                .accessibilityLabel(record.inLibrary ? "Remove from library" : "Add to library")

                Menu {
                    if let url = record.work?.url {
                        if model.settings.allowSharing {
                            ShareLink(item: url) { Label("Share", systemImage: "square.and.arrow.up") }
                        }
                        Button { browsing = BrowserLink(url: url) } label: { Label("Open in the in-app browser", systemImage: "globe") }
                        Link(destination: url) { Label("Open in Safari", systemImage: "safari") }
                    }
                    Button { editingNote = true } label: {
                        Label(record.note == nil ? "Add a note" : "Edit the note", systemImage: "note.text")
                    }
                    Button { showingCover = true } label: { Label("Cover", systemImage: "photo") }
                    Button { showingTracking = true } label: { Label("Tracking", systemImage: "chart.line.uptrend.xyaxis") }
                    if record.inLibrary {
                        Toggle(isOn: Binding(
                            get: { record.skipUpdates == true },
                            set: { skip in model.setSkipUpdates(skip, for: [key]) }
                        )) {
                            Label("Skip in update checks", systemImage: "bell.slash")
                        }
                    }
                    if record.inLibrary {
                        Toggle(isOn: Binding(
                            get: { record.settings.autoDownload ?? model.settings.downloads.autoDownload },
                            set: { value in model.updateRecord(key) { $0.settings.autoDownload = value } }
                        )) {
                            Label("Download new chapters", systemImage: "arrow.down.circle")
                        }
                    }
                    if record.inLibrary, !model.shelves.isEmpty {
                        ShelfMenu(model: model, keys: [key])
                    }
                    Button {
                        if let last = record.readingOrder.last { model.markReadThrough(last.id, in: key) }
                    } label: {
                        Label("Mark all as read", systemImage: "checkmark.circle")
                    }
                    Button { migrating = true } label: {
                        Label("Move to another source", systemImage: "arrow.triangle.swap")
                    }
                    if let downloads = record.work?.downloads, !downloads.isEmpty {
                        Section("Download from the site") {
                            ForEach(downloads.keys.sorted(), id: \.self) { format in
                                if let url = downloads[format] {
                                    Link(destination: url) { Label(format.uppercased(), systemImage: "doc") }
                                }
                            }
                        }
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
                .accessibilityLabel("More")
            }
        }
    }
}

@MainActor
struct ChapterRow: View {
    @Environment(AppModel.self) private var model
    let record: WorkRecord
    let chapter: Chapter
    let number: Int
    var showGroup = false
    /// Whether the chapter is picked, while the list is selecting; nil otherwise.
    var selected: Bool? = nil
    let open: () -> Void

    private var ref: ChapterRef { ChapterRef(work: record.key, chapterID: chapter.id) }

    var body: some View {
        Button(action: open) {
            HStack(spacing: 12) {
                if let selected {
                    Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                        .font(.title3)
                        .foregroundStyle(selected ? Color.shelfAccent : Color.secondary)
                        .padding(.leading, 12)
                        .accessibilityHidden(true)
                }
                Text(verbatim: String(number))
                    .font(.subheadline.monospacedDigit().weight(.semibold))
                    .foregroundStyle(.secondary)
                    .lineLimit(1).fixedSize()
                    .frame(minWidth: 32, alignment: .trailing)
                VStack(alignment: .leading, spacing: 2) {
                    Text(chapter.title).lineLimit(2)
                        .foregroundStyle(record.isRead(chapter.id) ? Color.secondary : Color.primary)
                    let details = [showGroup ? chapter.group : nil, chapter.publishedAt?.formatted(date: .abbreviated, time: .omitted)].compactMap { $0 }
                    if !details.isEmpty {
                        Text(details.joined(separator: " · ")).font(.caption).foregroundStyle(.tertiary)
                    }
                }
                Spacer()
                if record.newChapterIDs.contains(chapter.id) && !record.isRead(chapter.id) {
                    Text("NEW").font(.caption2.weight(.heavy)).foregroundStyle(.white)
                        .padding(.horizontal, 6).padding(.vertical, 2)
                        .background(Capsule().fill(Color.shelfBadge))
                }
                if record.position?.chapterID == chapter.id {
                    Image(systemName: "bookmark.fill").foregroundStyle(Color.shelfAccent).accessibilityLabel("Current chapter")
                }
                downloadState
            }
            .padding(.vertical, 11)
            .padding(.trailing, 14)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected == true ? .isSelected : [])
        .contextMenu {
            if record.isRead(chapter.id) {
                Button { model.markRead(chapter.id, in: record.key, false) } label: { Label("Mark unread", systemImage: "circle") }
            } else {
                Button { model.markRead(chapter.id, in: record.key) } label: { Label("Mark read", systemImage: "checkmark.circle") }
            }
            Button { model.markReadThrough(chapter.id, in: record.key) } label: {
                Label("Mark read up to here", systemImage: "checkmark.circle.badge.questionmark")
            }
            if LocalBooks.isLocal(record.key) {
                // Imported files are already on the device.
            } else if model.downloads.isDownloaded(ref) {
                Button(role: .destructive) { Task { await model.downloadManager.delete(ref) } } label: {
                    Label("Remove download", systemImage: "trash")
                }
            } else if model.downloads.job(for: ref) == nil {
                Button { model.download([chapter], of: record) } label: { Label("Download", systemImage: "arrow.down.circle") }
            }
            if let link = chapter.link {
                Link(destination: link) { Label("Open in browser", systemImage: "safari") }
            }
        }
    }

    @ViewBuilder
    private var downloadState: some View {
        if model.downloads.isDownloaded(ref) {
            Image(systemName: "checkmark.circle.fill").foregroundStyle(.tertiary).accessibilityLabel("Downloaded")
        } else if let job = model.downloads.job(for: ref) {
            if job.isFailed {
                Image(systemName: "exclamationmark.circle").foregroundStyle(Color.shelfWarning).accessibilityLabel("Download failed")
            } else {
                ProgressView(value: job.progress).progressViewStyle(.circular).controlSize(.mini)
                    .accessibilityLabel("Downloading")
            }
        }
    }
}

/// "Download" button with choices, showing progress while chapters save.
@MainActor
struct DownloadMenu: View {
    @Environment(AppModel.self) private var model
    let record: WorkRecord

    var body: some View {
        let order = record.readingOrder
        let downloadedCount = model.downloads.chapters(of: record.key).count
        let queued = model.downloads.jobs.filter { $0.ref.work == record.key }
        Menu {
            Button { model.download(order, of: record) } label: { Label("All \(order.count) chapters", systemImage: "square.and.arrow.down.on.square") }
            let unread = order.filter { !record.isRead($0.id) }
            if !unread.isEmpty && unread.count != order.count {
                Button { model.download(unread, of: record) } label: { Label("Unread (\(unread.count))", systemImage: "circle") }
            }
            let next = record.upcomingUnread(5)
            if !next.isEmpty {
                Button { model.download(next, of: record) } label: { Label("Next \(next.count)", systemImage: "forward") }
            }
            if !queued.isEmpty {
                Button(role: .destructive) {
                    Task { for job in queued { await model.downloadManager.cancel(job.ref) } }
                } label: { Label("Cancel \(queued.count) queued", systemImage: "xmark.circle") }
            }
            if downloadedCount > 0 {
                Button(role: .destructive) { model.deleteDownloads(of: record.key) } label: {
                    Label("Remove downloads", systemImage: "trash")
                }
            }
        } label: {
            Group {
                if !queued.isEmpty {
                    Label("Saving \(queued.count)", systemImage: "arrow.down.circle.dotted")
                } else if downloadedCount > 0 && downloadedCount >= order.count {
                    Label("Downloaded", systemImage: "checkmark")
                } else {
                    Label("Download", systemImage: "arrow.down.to.line")
                }
            }
            .frame(maxWidth: .infinity)
        }
        .buttonStyle(.bordered)
        .disabled(order.isEmpty)
    }
}
