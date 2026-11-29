import ShelfCore
import SwiftUI
import UIKit

struct StripChapter: Identifiable, Hashable {
    let id: String
    let title: String
    let pages: [ImagePage]
}

/// The vertical reader's display and gesture choices, from Settings and the work.
struct VerticalReaderOptions: Equatable {
    /// Trim plain margins at the sides of each page (not the top and bottom, which would
    /// break up a strip drawn across pages).
    var crop = false
    var tapLayout: TapLayout = .off
    var tapInvert: TapInvert = .none
    /// Space each side of the strip, as a share of the width.
    var paddingPortrait: CGFloat = 0
    var paddingLandscape: CGFloat = 0
    var holdToScroll = true
    var zoomEnabled = true
    var maxZoom: CGFloat = 3
    var doubleTapZoom = true
    var background: UIColor = .black
    /// Mouse wheel and trackpad scrolling, times normal.
    var wheelSpeed: CGFloat = 1
    var pencil: PencilAction = .nextPage

    @MainActor
    init(settings: AppSettings, crop: Bool) {
        self.crop = crop
        tapLayout = settings.webtoonTapLayout
        tapInvert = settings.tapInvert
        paddingPortrait = CGFloat(settings.webtoonPaddingPortrait)
        paddingLandscape = CGFloat(settings.webtoonPaddingLandscape)
        holdToScroll = settings.holdToScroll
        zoomEnabled = settings.zoomEnabled
        maxZoom = CGFloat(settings.maxZoom)
        doubleTapZoom = settings.doubleTapZoom && settings.zoomEnabled
        background = settings.readerBackground.uiColor
        wheelSpeed = CGFloat(settings.wheelSpeed)
        pencil = settings.pencilAction
    }

    init() {}

    var imageCrop: ImageLoader.Crop { crop ? .sides : .none }
}

/// Webtoon reader: images stacked edge to edge with no gaps, chapters joined end to end.
/// Images are decoded at screen width, and very tall strips are scaled to a safe size.
@MainActor
struct VerticalImageReader: UIViewControllerRepresentable {
    let chapters: [StripChapter]
    /// Where to start: chapter and 0...1 within it. Applied when the first chapter changes.
    let start: (chapterID: String, progress: Double)
    /// Set to jump within the current chapter (from the slider); cleared after use.
    @Binding var seek: Double?
    var autoScrollSpeed: Double
    /// False when the last loaded chapter is the newest one.
    var moreAfterLast: Bool
    /// The next chapter couldn't be loaded; the end of the strip says so instead of "Loading".
    var nextFailed = false
    var onPosition: (String, Double) -> Void
    var onNearEnd: () -> Void
    /// Scrolling up towards the top of the strip: time to add the chapter before it.
    var onNearStart: () -> Void = {}
    var onTap: () -> Void
    /// A tap stopped auto-scroll. The reader pauses it, so it doesn't start again on the next update.
    var onAutoScrollStopped: () -> Void = {}
    var options = VerticalReaderOptions()
    /// Goes up each time the reader asks for the page in the middle of the screen's options.
    var pageActionsRequest = 0
    /// A long press on a page (when press and hold doesn't scroll), or `pageActionsRequest`:
    /// the page, its chapter, and its number in the chapter from 0.
    var onPageActions: (ImagePage, String, Int) -> Void = { _, _, _ in }
    /// A page that won't load, to open in a web view.
    var onOpenInWeb: (ImagePage) -> Void = { _ in }
    /// Apple Pencil asked to start or stop auto-scroll.
    var onToggleAutoScroll: () -> Void = {}

    func makeUIViewController(context: Context) -> VerticalImageReaderController {
        let controller = VerticalImageReaderController()
        controller.callbacks = callbacks
        controller.options = options
        controller.pageActionsRequest = pageActionsRequest
        controller.set(chapters: chapters, start: start)
        return controller
    }

    func updateUIViewController(_ controller: VerticalImageReaderController, context: Context) {
        controller.callbacks = callbacks
        controller.options = options
        controller.set(chapters: chapters, start: start)
        controller.autoScrollSpeed = autoScrollSpeed
        if controller.pageActionsRequest != pageActionsRequest {
            controller.pageActionsRequest = pageActionsRequest
            // Not during the update: it sets the reader's state.
            DispatchQueue.main.async { controller.showCenterPageActions() }
        }
        controller.moreAfterLast = moreAfterLast
        controller.nextFailed = nextFailed
        if let seek {
            controller.seek(to: seek)
            DispatchQueue.main.async { self.seek = nil }
        }
    }

    private var callbacks: VerticalImageReaderController.Callbacks {
        .init(position: onPosition, nearEnd: onNearEnd, nearStart: onNearStart, tap: onTap, autoScrollStopped: onAutoScrollStopped,
              pageActions: onPageActions, openInWeb: onOpenInWeb, toggleAutoScroll: onToggleAutoScroll)
    }
}

final class VerticalImageReaderController: UIViewController, UICollectionViewDataSource, UICollectionViewDelegateFlowLayout,
    UIGestureRecognizerDelegate, UIPencilInteractionDelegate {
    struct Callbacks {
        var position: (String, Double) -> Void = { _, _ in }
        var nearEnd: () -> Void = {}
        var nearStart: () -> Void = {}
        var tap: () -> Void = {}
        var autoScrollStopped: () -> Void = {}
        var pageActions: (ImagePage, String, Int) -> Void = { _, _, _ in }
        var openInWeb: (ImagePage) -> Void = { _ in }
        var toggleAutoScroll: () -> Void = {}
    }

    var callbacks = Callbacks()
    var options = VerticalReaderOptions() {
        didSet { if options != oldValue { optionsChanged(from: oldValue) } }
    }
    var pageActionsRequest = 0
    var autoScrollSpeed: Double = 0 {
        didSet { updateAutoScroll() }
    }
    /// Press and hold: scrolling while a finger (down) or two (up) stay on the screen.
    private var hold: (direction: CGFloat, startY: CGFloat, multiplier: CGFloat)?
    /// Points a second for press and hold, before sliding changes it.
    private let holdSpeed: CGFloat = 220
    private lazy var holdOne = UILongPressGestureRecognizer(target: self, action: #selector(held(_:)))
    private lazy var holdTwo = UILongPressGestureRecognizer(target: self, action: #selector(held(_:)))
    private lazy var pagePress = UILongPressGestureRecognizer(target: self, action: #selector(pressed(_:)))
    private lazy var doubleTap = UITapGestureRecognizer(target: self, action: #selector(doubleTapped(_:)))
    /// Mouse wheel and trackpad scrolling at the person's speed (only when it isn't 1x).
    private lazy var wheel = UIPanGestureRecognizer(target: self, action: #selector(wheeled(_:)))
    private var wheelLast: CGFloat = 0
    var moreAfterLast = true {
        didSet { if moreAfterLast != oldValue { refreshLastFooter() } }
    }
    var nextFailed = false {
        didSet { if nextFailed != oldValue { refreshLastFooter() } }
    }

    private func refreshLastFooter() {
        guard isViewLoaded, !chapters.isEmpty else { return }
        let last = IndexPath(item: 0, section: chapters.count - 1)
        if let footer = collectionView.supplementaryView(forElementKind: UICollectionView.elementKindSectionFooter, at: last) as? ChapterFooter {
            footer.configure(ended: chapters[last.section].title, next: nil, more: moreAfterLast, failed: nextFailed)
        }
    }

    private var chapters: [StripChapter] = []
    private var aspects: [URL: CGFloat] = [:]
    private var pendingStart: (chapterID: String, progress: Double)?
    private var lastReported: (String, Int)?
    private var lastReportTime: CFTimeInterval = 0
    /// When "near the end" was last sent: once a second is plenty to start (or retry) loading
    /// the next chapter, instead of on every frame of scrolling.
    private var nearEndSentAt: CFTimeInterval = 0
    private var nearStartSentAt: CFTimeInterval = 0
    /// Where the strip was at the last scroll event, to tell scrolling up from scrolling down.
    private var lastOffsetY: CGFloat = 0
    /// Pages whose real shape arrived since the last layout pass; applied together.
    private var pendingAspects: [IndexPath: URL] = [:]
    private var aspectFlushScheduled = false
    /// How many pages ahead to fetch, across chapter ends too.
    private let prefetchAhead = 5
    /// Saving the position updates the whole app, so while scrolling it goes at most this often.
    private let reportInterval: CFTimeInterval = 0.5
    private var displayLink: CADisplayLink?
    private var lastTick: CFTimeInterval = 0
    private let footerHeight: CGFloat = 150
    /// Pinch zoom: the whole strip is scaled inside this, and scrolls on underneath.
    private let zoomView = UIScrollView()
    private let zoomHandler = StripZoom()
    /// Pages are decoded this many times wider than the screen (never wider than the
    /// source), so they stay sharp when zoomed in.
    private let zoomDecodeFactor: CGFloat = 2

    private lazy var collectionView: UICollectionView = {
        let layout = UICollectionViewFlowLayout()
        layout.minimumLineSpacing = 0
        layout.minimumInteritemSpacing = 0
        let view = UICollectionView(frame: .zero, collectionViewLayout: layout)
        view.backgroundColor = .black
        view.dataSource = self
        view.delegate = self
        view.contentInsetAdjustmentBehavior = .never
        view.showsVerticalScrollIndicator = false
        view.register(StripCell.self, forCellWithReuseIdentifier: "page")
        view.register(ChapterFooter.self, forSupplementaryViewOfKind: UICollectionView.elementKindSectionFooter, withReuseIdentifier: "footer")
        return view
    }()

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = options.background
        zoomView.frame = view.bounds
        zoomView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        zoomView.backgroundColor = options.background
        zoomView.minimumZoomScale = 1
        zoomView.maximumZoomScale = options.zoomEnabled ? options.maxZoom : 1
        zoomView.bouncesZoom = true
        zoomView.showsVerticalScrollIndicator = false
        zoomView.showsHorizontalScrollIndicator = false
        zoomView.contentInsetAdjustmentBehavior = .never
        zoomView.scrollsToTop = false
        zoomHandler.content = collectionView
        zoomView.delegate = zoomHandler
        view.addSubview(zoomView)
        collectionView.frame = zoomView.bounds
        zoomView.addSubview(collectionView)
        doubleTap.numberOfTapsRequired = 2
        doubleTap.cancelsTouchesInView = false
        doubleTap.isEnabled = options.doubleTapZoom
        collectionView.addGestureRecognizer(doubleTap)
        let tap = UITapGestureRecognizer(target: self, action: #selector(tapped(_:)))
        tap.cancelsTouchesInView = false
        tap.require(toFail: doubleTap)
        collectionView.addGestureRecognizer(tap)
        for (press, touches) in [(holdOne, 1), (holdTwo, 2)] {
            press.numberOfTouchesRequired = touches
            press.minimumPressDuration = 0.3
            press.allowableMovement = 12
            press.delegate = self
            collectionView.addGestureRecognizer(press)
        }
        pagePress.minimumPressDuration = 0.5
        pagePress.delegate = self
        collectionView.addGestureRecognizer(pagePress)
        // Only scroll-wheel and trackpad events, never a finger.
        wheel.allowedScrollTypesMask = .all
        wheel.maximumNumberOfTouches = 0
        collectionView.addGestureRecognizer(wheel)
        let pencil = UIPencilInteraction()
        pencil.delegate = self
        view.addInteraction(pencil)
        applyGestureOptions()
    }

    /// Settings changed while reading.
    private func optionsChanged(from old: VerticalReaderOptions) {
        guard isViewLoaded else { return }
        view.backgroundColor = options.background
        zoomView.backgroundColor = options.background
        collectionView.backgroundColor = options.background
        zoomView.maximumZoomScale = options.zoomEnabled ? options.maxZoom : 1
        if zoomView.zoomScale > zoomView.maximumZoomScale { zoomView.setZoomScale(zoomView.maximumZoomScale, animated: true) }
        applyGestureOptions()
        if old.crop != options.crop || old.paddingPortrait != options.paddingPortrait || old.paddingLandscape != options.paddingLandscape {
            // Page shapes and widths change: lay the strip out again where it is.
            let position = currentPosition()
            aspects = [:]
            pendingAspects = [:]
            collectionView.reloadData()
            collectionView.layoutIfNeeded()
            if let position { scroll(toChapter: position.0, progress: position.1) }
        } else if old.background != options.background {
            for cell in collectionView.visibleCells { (cell as? StripCell)?.background = options.background }
        }
    }

    private func applyGestureOptions() {
        doubleTap.isEnabled = options.doubleTapZoom
        holdOne.isEnabled = options.holdToScroll
        holdTwo.isEnabled = options.holdToScroll
        pagePress.isEnabled = !options.holdToScroll
        let customWheel = abs(options.wheelSpeed - 1) > 0.01
        wheel.isEnabled = customWheel
        collectionView.panGestureRecognizer.allowedScrollTypesMask = customWheel ? [] : .all
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
        false
    }

    // MARK: Press and hold

    @objc private func held(_ gesture: UILongPressGestureRecognizer) {
        let y = gesture.location(in: view).y
        switch gesture.state {
        case .began:
            let direction: CGFloat = gesture === holdTwo ? -1 : 1
            hold = (direction, y, 1)
            UISelectionFeedbackGenerator().selectionChanged()
            startDisplayLink()
        case .changed:
            guard var current = hold else { return }
            // Sliding the way it scrolls speeds it up, the other way slows it down.
            let distance = (y - current.startY) * current.direction
            current.multiplier = min(6, max(0.2, pow(2, distance / 90)))
            hold = current
        default:
            hold = nil
            if autoScrollSpeed <= 0 { stopDisplayLink() }
            reportPosition(force: true)
        }
    }

    /// A long press on a page, when press and hold doesn't scroll: that page's options.
    @objc private func pressed(_ gesture: UILongPressGestureRecognizer) {
        guard gesture.state == .began,
              let path = collectionView.indexPathForItem(at: gesture.location(in: collectionView)) else { return }
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        showActions(at: path)
    }

    private func showActions(at path: IndexPath) {
        guard path.section < chapters.count, path.item < chapters[path.section].pages.count else { return }
        let chapter = chapters[path.section]
        callbacks.pageActions(chapter.pages[path.item], chapter.id, path.item)
    }

    /// The options for the page in the middle of the screen, from the reader's menu.
    func showCenterPageActions() {
        guard isViewLoaded else { return }
        let point = CGPoint(x: collectionView.bounds.midX, y: collectionView.contentOffset.y + collectionView.bounds.height / 2)
        if let path = collectionView.indexPathForItem(at: point) ?? collectionView.indexPathsForVisibleItems.sorted().first {
            showActions(at: path)
        }
    }

    // MARK: Wheel and Pencil

    @objc private func wheeled(_ gesture: UIPanGestureRecognizer) {
        let y = gesture.translation(in: collectionView).y
        switch gesture.state {
        case .began:
            wheelLast = y
        case .changed:
            let delta = (y - wheelLast) * options.wheelSpeed
            wheelLast = y
            let maxY = max(0, collectionView.contentSize.height - collectionView.bounds.height)
            collectionView.contentOffset.y = min(maxY, max(0, collectionView.contentOffset.y - delta))
        default:
            reportPosition(force: true)
        }
    }

    func pencilInteractionDidTap(_ interaction: UIPencilInteraction) {
        pencilAction()
    }

    @available(iOS 17.5, *)
    func pencilInteraction(_ interaction: UIPencilInteraction, didReceiveSqueeze squeeze: UIPencilInteraction.Squeeze) {
        if squeeze.phase == .ended { pencilAction() }
    }

    private func pencilAction() {
        switch options.pencil {
        case .off: break
        case .nextPage: step(1)
        case .autoScroll: callbacks.toggleAutoScroll()
        }
    }

    /// Moves most of a screen down or up, keeping a strip of the last view in sight.
    private func step(_ direction: CGFloat) {
        let maxY = max(0, collectionView.contentSize.height - collectionView.bounds.height)
        let y = min(maxY, max(0, collectionView.contentOffset.y + direction * collectionView.bounds.height * 0.85))
        let animated = !UIAccessibility.isReduceMotionEnabled
        collectionView.setContentOffset(CGPoint(x: 0, y: y), animated: animated)
        if !animated { reportPosition(force: true) }
    }

    override var canBecomeFirstResponder: Bool { true }

    override var keyCommands: [UIKeyCommand]? {
        [
            UIKeyCommand(input: " ", modifierFlags: [], action: #selector(keyDown)),
            UIKeyCommand(input: " ", modifierFlags: .shift, action: #selector(keyUp)),
            UIKeyCommand(input: UIKeyCommand.inputPageDown, modifierFlags: [], action: #selector(keyDown)),
            UIKeyCommand(input: UIKeyCommand.inputPageUp, modifierFlags: [], action: #selector(keyUp)),
        ]
    }

    @objc private func keyDown() { step(1) }
    @objc private func keyUp() { step(-1) }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        // The strip is laid out at screen size; zooming scales it, so only resize it unzoomed.
        // Exactly unzoomed: while a pinch has it bounced below 1x the strip carries a scale
        // transform, and setting its frame then leaves it the wrong size.
        if abs(zoomView.zoomScale - 1) < 0.001, collectionView.frame.size != zoomView.bounds.size {
            collectionView.frame = CGRect(origin: .zero, size: zoomView.bounds.size)
            zoomView.contentSize = zoomView.bounds.size
        }
        applyPendingStart()
    }

    /// Double tap: zoom in to 2x around the tap, or back out.
    @objc private func doubleTapped(_ gesture: UITapGestureRecognizer) {
        if zoomView.zoomScale > 1.01 {
            zoomView.setZoomScale(1, animated: true)
            return
        }
        guard options.zoomEnabled else { return }
        // Where the tap is on the (unzoomed) screen-sized strip view.
        let inStrip = gesture.location(in: collectionView)
        let point = CGPoint(x: inStrip.x - collectionView.bounds.minX, y: inStrip.y - collectionView.bounds.minY)
        let scale: CGFloat = min(2, options.maxZoom)
        let size = zoomView.bounds.size
        UIView.animate(withDuration: 0.25, delay: 0, options: [.curveEaseInOut, .allowUserInteraction]) {
            self.zoomView.zoomScale = scale
            let x = min(max(0, point.x * scale - size.width / 2), size.width * scale - size.width)
            let y = min(max(0, point.y * scale - size.height / 2), size.height * scale - size.height)
            self.zoomView.contentOffset = CGPoint(x: x, y: y)
        }
    }

    override func viewWillTransition(to size: CGSize, with coordinator: UIViewControllerTransitionCoordinator) {
        super.viewWillTransition(to: size, with: coordinator)
        zoomView.setZoomScale(1, animated: false)
        let position = currentPosition()
        coordinator.animate(alongsideTransition: { _ in
            self.collectionView.collectionViewLayout.invalidateLayout()
        }, completion: { _ in
            if let position { self.scroll(toChapter: position.0, progress: position.1) }
        })
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        updateAutoScroll()
        becomeFirstResponder()
    }

    // The display link holds on to this controller, so stop it when the reader closes.
    // Closing mid-scroll: the last place reported can be half a second old, so send the real one.
    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        reportPosition(force: true)
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        displayLink?.invalidate()
        displayLink = nil
    }

    func set(chapters new: [StripChapter], start: (chapterID: String, progress: Double)) {
        loadViewIfNeeded()
        let oldIDs = chapters.map(\.id)
        let newIDs = new.map(\.id)
        if newIDs == oldIDs { return }
        // The chapters already shown, with more added after them, before them, or both.
        if let first = oldIDs.first, let offset = newIDs.firstIndex(of: first), offset + oldIDs.count <= newIDs.count,
           Array(newIDs[offset..<(offset + oldIDs.count)]) == oldIDs {
            extend(to: new, before: offset)
        } else {
            chapters = new
            pendingAspects = [:]
            nearEndSentAt = 0
            nearStartSentAt = 0
            collectionView.reloadData()
            pendingStart = start
            view.setNeedsLayout()
        }
    }

    /// Adds chapters around the ones shown: `before` of them above, the rest below. Adding
    /// above pushes everything down, so the strip is moved by the same amount and the page
    /// being read stays where it is on screen.
    private func extend(to new: [StripChapter], before: Int) {
        let old = chapters.count
        var added = IndexSet(integersIn: 0..<before)
        added.insert(integersIn: (before + old)..<new.count)
        guard before > 0 else {
            chapters = new
            UIView.performWithoutAnimation { collectionView.insertSections(added) }
            refreshFooter(at: old - 1)
            return
        }
        collectionView.layoutIfNeeded()
        let layout = collectionView.collectionViewLayout
        let anchor = chapters[0].pages.isEmpty ? nil : layout.layoutAttributesForItem(at: IndexPath(item: 0, section: 0))?.frame.minY
        let offset = collectionView.contentOffset.y
        let height = collectionView.contentSize.height
        chapters = new
        // Page shapes noted for the chapters that were there now belong further down.
        var moved: [IndexPath: URL] = [:]
        for (path, url) in pendingAspects { moved[IndexPath(item: path.item, section: path.section + before)] = url }
        pendingAspects = moved
        UIView.performWithoutAnimation {
            collectionView.insertSections(added)
            collectionView.layoutIfNeeded()
            var shift = collectionView.contentSize.height - height
            if let anchor, let now = layout.layoutAttributesForItem(at: IndexPath(item: 0, section: before))?.frame.minY {
                shift = now - anchor
            }
            collectionView.contentOffset.y = offset + shift
        }
        lastOffsetY = collectionView.contentOffset.y
        refreshFooter(at: before + old - 1)
    }

    /// The end of a chapter that just got a chapter after it names that chapter.
    private func refreshFooter(at section: Int) {
        guard section >= 0, section + 1 < chapters.count else { return }
        let path = IndexPath(item: 0, section: section)
        if let footer = collectionView.supplementaryView(forElementKind: UICollectionView.elementKindSectionFooter, at: path) as? ChapterFooter {
            footer.configure(ended: chapters[section].title, next: chapters[section + 1].title, more: moreAfterLast, failed: nextFailed)
        }
    }

    func seek(to progress: Double) {
        guard let position = currentPosition() else { return }
        scroll(toChapter: position.0, progress: progress)
    }

    private func applyPendingStart() {
        guard let start = pendingStart, collectionView.bounds.width > 0, !chapters.isEmpty else { return }
        pendingStart = nil
        collectionView.layoutIfNeeded()
        scroll(toChapter: start.chapterID, progress: start.progress)
    }

    // MARK: Geometry

    private func sectionRange(_ section: Int) -> ClosedRange<CGFloat>? {
        guard section < chapters.count, !chapters[section].pages.isEmpty else { return nil }
        let layout = collectionView.collectionViewLayout
        guard let first = layout.layoutAttributesForItem(at: IndexPath(item: 0, section: section)),
              let footer = layout.layoutAttributesForSupplementaryView(ofKind: UICollectionView.elementKindSectionFooter, at: IndexPath(item: 0, section: section))
        else { return nil }
        return first.frame.minY...max(first.frame.minY + 1, footer.frame.minY)
    }

    private func scroll(toChapter id: String, progress: Double) {
        guard let section = chapters.firstIndex(where: { $0.id == id }), let range = sectionRange(section) else { return }
        let span = max(1, range.upperBound - range.lowerBound - collectionView.bounds.height)
        let y = range.lowerBound + span * CGFloat(progress)
        let maxY = max(0, collectionView.contentSize.height - collectionView.bounds.height)
        collectionView.setContentOffset(CGPoint(x: 0, y: min(maxY, max(0, y))), animated: false)
        reportPosition(force: true)
    }

    /// The chapter at the middle of the screen and how far through it we are.
    private func currentPosition() -> (String, Double)? {
        let probe = collectionView.contentOffset.y + collectionView.bounds.height * 0.5
        for section in chapters.indices {
            guard let range = sectionRange(section) else { continue }
            if probe <= range.upperBound + footerHeight || section == chapters.count - 1 {
                let progress = (collectionView.contentOffset.y - range.lowerBound) / max(1, range.upperBound - range.lowerBound - collectionView.bounds.height)
                return (chapters[section].id, Double(min(1, max(0, progress))))
            }
        }
        return nil
    }

    // MARK: Scrolling

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        reportPosition(force: false)
        let y = scrollView.contentOffset.y
        // Only a finger (or its momentum) going up asks for the chapter before: opening a
        // chapter at its top shouldn't fetch the previous one every time.
        if y < lastOffsetY, y < scrollView.bounds.height * 1.5, scrollView.isDragging || scrollView.isDecelerating {
            let now = CACurrentMediaTime()
            if now - nearStartSentAt >= 1 {
                nearStartSentAt = now
                callbacks.nearStart()
            }
        }
        lastOffsetY = y
        if scrollView.contentOffset.y + scrollView.bounds.height * 3 > scrollView.contentSize.height {
            let now = CACurrentMediaTime()
            if now - nearEndSentAt >= 1 {
                nearEndSentAt = now
                callbacks.nearEnd()
            }
        }
    }

    func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
        if !decelerate { reportPosition(force: true) }
    }

    func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) {
        reportPosition(force: true)
    }

    func scrollViewDidEndScrollingAnimation(_ scrollView: UIScrollView) {
        reportPosition(force: true)
    }

    /// Tells the reader where we are. Each report saves the position and redraws the reader's
    /// bars, so while the finger or momentum is moving it's sent at most every half second
    /// (or right away when a new chapter starts), and once more when scrolling stops.
    private func reportPosition(force: Bool) {
        guard let position = currentPosition() else { return }
        let bucket = Int(position.1 * 200)
        guard lastReported?.0 != position.0 || lastReported?.1 != bucket else { return }
        let now = CACurrentMediaTime()
        let newChapter = lastReported?.0 != position.0
        guard force || newChapter || now - lastReportTime >= reportInterval else { return }
        lastReported = (position.0, bucket)
        lastReportTime = now
        callbacks.position(position.0, position.1)
    }

    @objc private func tapped(_ gesture: UITapGestureRecognizer) {
        if displayLink != nil, hold == nil {
            // Stops here at once; the reader then keeps it paused until it's resumed.
            autoScrollSpeed = 0
            callbacks.autoScrollStopped()
            return
        }
        let point = gesture.location(in: view)
        let size = view.bounds.size
        guard size.width > 0, size.height > 0, !UIAccessibility.isVoiceOverRunning else {
            callbacks.tap()
            return
        }
        switch TapZones.action(x: point.x / size.width, y: point.y / size.height, layout: options.tapLayout, invert: options.tapInvert) {
        case .next: step(1)
        case .previous: step(-1)
        case .menu: callbacks.tap()
        }
    }

    private func updateAutoScroll() {
        if autoScrollSpeed > 0 {
            startDisplayLink()
        } else if hold == nil {
            stopDisplayLink()
        }
    }

    private func startDisplayLink() {
        guard displayLink == nil else { return }
        let link = CADisplayLink(target: self, selector: #selector(tick(_:)))
        link.add(to: .main, forMode: .common)
        displayLink = link
        lastTick = 0
    }

    private func stopDisplayLink() {
        guard displayLink != nil else { return }
        displayLink?.invalidate()
        displayLink = nil
        reportPosition(force: true)
    }

    @objc private func tick(_ link: CADisplayLink) {
        defer { lastTick = link.timestamp }
        guard lastTick > 0, !collectionView.isDragging else { return }
        let dt = link.timestamp - lastTick
        let speed: CGFloat = hold.map { holdSpeed * $0.multiplier * $0.direction } ?? CGFloat(autoScrollSpeed)
        let maxY = collectionView.contentSize.height - collectionView.bounds.height
        let y = min(maxY, collectionView.contentOffset.y + speed * CGFloat(dt))
        collectionView.contentOffset.y = max(0, y)
        // At the very end nothing scrolls any more, so no scroll event sends the last place.
        if y >= maxY || y <= 0 { reportPosition(force: true) }
    }

    // MARK: Data source

    func numberOfSections(in collectionView: UICollectionView) -> Int { chapters.count }

    func collectionView(_ collectionView: UICollectionView, numberOfItemsInSection section: Int) -> Int {
        chapters[section].pages.count
    }

    func collectionView(_ collectionView: UICollectionView, cellForItemAt indexPath: IndexPath) -> UICollectionViewCell {
        let cell = collectionView.dequeueReusableCell(withReuseIdentifier: "page", for: indexPath) as! StripCell
        let page = chapters[indexPath.section].pages[indexPath.item]
        let decodeWidth = pageWidth * zoomDecodeFactor
        let chapterID = chapters[indexPath.section].id
        cell.background = options.background
        cell.onOpenInWeb = { [weak self] in self?.callbacks.openInWeb(page) }
        cell.accessibilityLabel = "Page \(indexPath.item + 1) of \(chapters[indexPath.section].pages.count)"
        cell.accessibilityCustomActions = [
            UIAccessibilityCustomAction(name: "Page options") { [weak self] _ in
                self?.callbacks.pageActions(page, chapterID, indexPath.item)
                return true
            },
        ]
        cell.show(page, decodeWidth: decodeWidth, crop: options.imageCrop) { [weak self] aspect in
            self?.learned(aspect: aspect, for: page.url, at: indexPath)
        }
        prefetch(after: indexPath, width: decodeWidth)
        return cell
    }

    /// Loads the next few pages, into the next chapter too, before they're on screen. Each
    /// one's real height is applied as soon as it arrives, while it's still off screen, so
    /// the page doesn't change size (and shove what's below it) as it scrolls into view.
    private func prefetch(after indexPath: IndexPath, width: CGFloat) {
        var section = indexPath.section
        var item = indexPath.item + 1
        var count = 0
        while count < prefetchAhead, section < chapters.count {
            let pages = chapters[section].pages
            if item >= pages.count {
                section += 1
                item = 0
                continue
            }
            let page = pages[item]
            let target = IndexPath(item: item, section: section)
            let crop = options.imageCrop
            if ImageLoader.shared.cachedSlices(page, width: width, crop: crop) == nil {
                Task(priority: .utility) { [weak self] in
                    guard let loaded = try? await ImageLoader.shared.load(page, width: width, urgent: false, sliced: true, crop: crop) else { return }
                    self?.learned(aspect: loaded.aspect, for: page.url, at: target)
                }
            }
            item += 1
            count += 1
        }
    }

    func collectionView(_ collectionView: UICollectionView, viewForSupplementaryElementOfKind kind: String, at indexPath: IndexPath) -> UICollectionReusableView {
        let footer = collectionView.dequeueReusableSupplementaryView(ofKind: kind, withReuseIdentifier: "footer", for: indexPath) as! ChapterFooter
        let next = indexPath.section + 1 < chapters.count ? chapters[indexPath.section + 1].title : nil
        footer.configure(ended: chapters[indexPath.section].title, next: next, more: moreAfterLast, failed: nextFailed)
        return footer
    }

    func collectionView(_ collectionView: UICollectionView, layout: UICollectionViewLayout, sizeForItemAt indexPath: IndexPath) -> CGSize {
        let page = chapters[indexPath.section].pages[indexPath.item]
        let width = pageWidth
        let aspect = aspects[page.url] ?? ImageLoader.shared.knownAspect(page.url, crop: options.imageCrop) ?? 1.4
        return CGSize(width: width, height: max(1, (width * aspect).rounded()))
    }

    /// The share of the width left empty at each side, for the screen's shape now.
    private var sidePadding: CGFloat {
        let bounds = collectionView.bounds
        let padding = bounds.width > bounds.height ? options.paddingLandscape : options.paddingPortrait
        return min(0.4, max(0, padding))
    }

    /// How wide the pages are, after the side padding.
    private var pageWidth: CGFloat {
        let width = collectionView.bounds.width
        return max(1, (width * (1 - 2 * sidePadding)).rounded())
    }

    func collectionView(_ collectionView: UICollectionView, layout: UICollectionViewLayout, insetForSectionAt section: Int) -> UIEdgeInsets {
        let side = ((collectionView.bounds.width - pageWidth) / 2).rounded(.down)
        return UIEdgeInsets(top: 0, left: side, bottom: 0, right: side)
    }

    func collectionView(_ collectionView: UICollectionView, layout: UICollectionViewLayout, referenceSizeForFooterInSection section: Int) -> CGSize {
        CGSize(width: collectionView.bounds.width, height: footerHeight)
    }

    /// When an image's real size arrives, resize its cell without making the page jump.
    /// It compares against the cell's laid-out height, not a remembered aspect: the loader
    /// records the real aspect before this runs, so comparing aspects found no change and
    /// left tall manhwa strips squeezed into the 1.4 guess.
    ///
    /// Several pages often arrive in the same moment (prefetches finishing together), so the
    /// changes are gathered and applied in one layout pass instead of one per page.
    private func learned(aspect: CGFloat, for url: URL, at indexPath: IndexPath) {
        aspects[url] = aspect
        pendingAspects[indexPath] = url
        guard !aspectFlushScheduled else { return }
        aspectFlushScheduled = true
        DispatchQueue.main.async { [weak self] in self?.applyLearnedAspects() }
    }

    /// Where a page is now. A chapter added above moves every page down a section after
    /// its load was started, so the place noted then can be out of date.
    private func place(of url: URL, noted: IndexPath) -> IndexPath? {
        for section in [noted.section] + Array(chapters.indices) where section < chapters.count {
            let pages = chapters[section].pages
            if noted.item < pages.count, pages[noted.item].url == url { return IndexPath(item: noted.item, section: section) }
        }
        return nil
    }

    private func applyLearnedAspects() {
        aspectFlushScheduled = false
        let pending = pendingAspects
        pendingAspects = [:]
        let width = pageWidth
        guard collectionView.bounds.width > 0 else { return }
        let top = collectionView.contentOffset.y
        var changed = false
        var shiftAbove: CGFloat = 0
        for (noted, url) in pending {
            guard let indexPath = place(of: url, noted: noted),
                  let aspect = aspects[url],
                  let frame = collectionView.layoutAttributesForItem(at: indexPath)?.frame else { continue }
            let delta = max(1, (width * aspect).rounded()) - frame.height
            guard abs(delta) > 0.5 else { continue }
            changed = true
            // Pages wholly above the screen grow or shrink the content above us; move with
            // them so the page being read stays put.
            if frame.maxY <= top + 1 { shiftAbove += delta }
        }
        guard changed else { return }
        UIView.performWithoutAnimation {
            let context = UICollectionViewFlowLayoutInvalidationContext()
            context.invalidateFlowLayoutDelegateMetrics = true
            collectionView.collectionViewLayout.invalidateLayout(with: context)
            collectionView.layoutIfNeeded()
            if shiftAbove != 0 { collectionView.contentOffset.y += shiftAbove }
        }
    }
}

/// The zoom view's delegate: kept apart from the controller, which is the strip's own
/// scroll delegate and would otherwise get the zoom view's scroll events too.
final class StripZoom: NSObject, UIScrollViewDelegate {
    weak var content: UIView?
    func viewForZooming(in scrollView: UIScrollView) -> UIView? { content }
}

final class StripCell: UICollectionViewCell {
    private let pageView = SlicedImageView()
    private let spinner = UIActivityIndicatorView(style: .medium)
    /// Shown when the page won't load: try again, or open it on the web.
    private let failure = UIStackView()
    private var task: Task<Void, Never>?
    private var url: URL?
    private var retry: (() -> Void)?
    var onOpenInWeb: () -> Void = {}
    var background: UIColor = .black {
        didSet { contentView.backgroundColor = background }
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        contentView.backgroundColor = background
        isAccessibilityElement = true
        accessibilityTraits = .image
        pageView.frame = contentView.bounds
        pageView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        contentView.addSubview(pageView)
        spinner.color = .gray
        spinner.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(spinner)
        let message = UILabel()
        message.text = "This page didn't load."
        message.textColor = UIColor(white: 0.75, alpha: 1)
        message.font = .preferredFont(forTextStyle: .subheadline)
        message.adjustsFontForContentSizeCategory = true
        message.numberOfLines = 0
        message.textAlignment = .center
        var again = UIButton.Configuration.bordered()
        again.title = "Try again"
        var web = UIButton.Configuration.bordered()
        web.title = "Open in web view"
        let buttons = UIStackView(arrangedSubviews: [
            UIButton(configuration: again, primaryAction: UIAction { [weak self] _ in self?.retry?() }),
            UIButton(configuration: web, primaryAction: UIAction { [weak self] _ in self?.onOpenInWeb() }),
        ])
        buttons.spacing = 12
        failure.axis = .vertical
        failure.alignment = .center
        failure.spacing = 12
        failure.addArrangedSubview(message)
        failure.addArrangedSubview(buttons)
        failure.isHidden = true
        failure.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(failure)
        NSLayoutConstraint.activate([
            spinner.centerXAnchor.constraint(equalTo: contentView.centerXAnchor),
            spinner.centerYAnchor.constraint(equalTo: contentView.centerYAnchor),
            failure.centerXAnchor.constraint(equalTo: contentView.centerXAnchor),
            failure.centerYAnchor.constraint(equalTo: contentView.centerYAnchor),
            failure.leadingAnchor.constraint(greaterThanOrEqualTo: contentView.leadingAnchor, constant: 16),
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override func prepareForReuse() {
        super.prepareForReuse()
        task?.cancel()
        pageView.slices = []
        url = nil
        retry = nil
        failure.isHidden = true
        isAccessibilityElement = true
    }

    /// `decodeWidth` is the width in points to decode at: wider than the cell, so the page
    /// stays sharp when zoomed in.
    func show(_ page: ImagePage, decodeWidth: CGFloat, crop: ImageLoader.Crop = .none, learned: @escaping (CGFloat) -> Void) {
        url = page.url
        failure.isHidden = true
        retry = { [weak self] in self?.show(page, decodeWidth: decodeWidth, crop: crop, learned: learned) }
        if let hit = ImageLoader.shared.cachedSlices(page, width: decodeWidth, crop: crop) {
            pageView.slices = hit
            spinner.stopAnimating()
            let height = hit.reduce(0) { $0 + $1.size.height }
            let aspect = ImageLoader.shared.knownAspect(page.url, crop: crop) ?? height / max(hit[0].size.width, 1)
            // Sizes the cell if it was laid out before the image's shape was known
            // (applied after this cell is handed back, together with any others).
            learned(aspect)
            return
        }
        spinner.startAnimating()
        task?.cancel()
        task = Task { [weak self] in
            let loaded = try? await ImageLoader.shared.load(page, width: decodeWidth, sliced: true, crop: crop)
            guard let self, self.url == page.url, !Task.isCancelled else { return }
            self.spinner.stopAnimating()
            if let loaded {
                self.pageView.slices = loaded.slices
                learned(loaded.aspect)
            } else {
                // The buttons need to be reachable, so the cell stops being one element.
                self.failure.isHidden = false
                self.isAccessibilityElement = false
            }
        }
    }
}

/// A page shown as slices stacked top to bottom (a tall strip is cut up so the GPU can draw
/// it at full size). The whole page is fitted in the view without stretching: if a cell's
/// height is ever off, the page shows letterboxed, not squashed.
final class SlicedImageView: UIView {
    var slices: [UIImage] = [] {
        didSet {
            while views.count < slices.count {
                let view = UIImageView()
                view.contentMode = .scaleToFill
                addSubview(view)
                views.append(view)
            }
            for (i, view) in views.enumerated() {
                view.image = i < slices.count ? slices[i] : nil
                view.isHidden = i >= slices.count
            }
            setNeedsLayout()
        }
    }

    private var views: [UIImageView] = []

    override func layoutSubviews() {
        super.layoutSubviews()
        guard let first = slices.first, first.size.width > 0, bounds.width > 0 else { return }
        let total = slices.reduce(0) { $0 + $1.size.height }
        let fit = min(bounds.width / first.size.width, bounds.height / max(total, 1))
        let size = CGSize(width: first.size.width * fit, height: total * fit)
        var y = (bounds.height - size.height) / 2
        let x = (bounds.width - size.width) / 2
        for (i, slice) in slices.enumerated() {
            let h = slice.size.height * fit
            views[i].frame = CGRect(x: x, y: y, width: size.width, height: h)
            y += h
        }
    }
}

final class ChapterFooter: UICollectionReusableView {
    private let label = UILabel()

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = UIColor(white: 0.06, alpha: 1)
        label.numberOfLines = 0
        label.textAlignment = .center
        label.textColor = UIColor(white: 0.7, alpha: 1)
        label.font = .preferredFont(forTextStyle: .subheadline)
        label.translatesAutoresizingMaskIntoConstraints = false
        addSubview(label)
        NSLayoutConstraint.activate([
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 24),
            label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -24),
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    func configure(ended: String, next: String?, more: Bool, failed: Bool = false) {
        let after = next.map { "\n\nNext: \($0)" }
            ?? (more && failed ? "\n\nThe next chapter didn't load."
                : more ? "\n\nLoading the next chapter…" : "\n\nYou're caught up. New chapters will show a badge in your library.")
        label.text = "End of \(ended)" + after
    }
}
