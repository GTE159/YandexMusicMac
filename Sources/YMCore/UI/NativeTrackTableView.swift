import SwiftUI
import AppKit

// MARK: - Reusable SwiftUI Column Header

/// Standard column header matching `NativeTrackRowMetrics` pixel-for-pixel across screens.
public struct NativeTrackTableHeaderRow: View {
    public var showAlbum: Bool = true
    public var isCompactWidth: Bool
    public var isMiniWidth: Bool
    public var horizontalPadding: CGFloat = NativeTrackRowMetrics.defaultHorizontalPadding
    public var isChartStyle: Bool = false

    public init(
        showAlbum: Bool = true,
        isCompactWidth: Bool,
        isMiniWidth: Bool,
        horizontalPadding: CGFloat = NativeTrackRowMetrics.defaultHorizontalPadding,
        isChartStyle: Bool = false
    ) {
        self.showAlbum = showAlbum
        self.isCompactWidth = isCompactWidth
        self.isMiniWidth = isMiniWidth
        self.horizontalPadding = horizontalPadding
        self.isChartStyle = isChartStyle
    }

    public var body: some View {
        let spacing = NativeTrackRowMetrics.columnSpacing(isMiniWidth: isMiniWidth)
        let innerPad = NativeTrackRowMetrics.innerHorizontalPadding(isMiniWidth: isMiniWidth)

        VStack(spacing: 0) {
            HStack(spacing: spacing) {
                Text("#")
                    .frame(width: NativeTrackRowMetrics.indexColumnWidth(isMiniWidth: isMiniWidth, isChartStyle: isChartStyle), alignment: .center)

                Color.clear
                    .frame(width: NativeTrackRowMetrics.coverSize, height: 1)

                Text("ТРЕК")
                    .frame(minWidth: NativeTrackRowMetrics.titleMinWidth(isMiniWidth: isMiniWidth), alignment: .leading)

                Spacer(minLength: 4)

                if showAlbum && !isCompactWidth {
                    Text("АЛЬБОМ")
                        .frame(width: NativeTrackRowMetrics.albumColumnWidth, alignment: .leading)
                }

                Color.clear
                    .frame(width: NativeTrackRowMetrics.heartColumnWidth(isMiniWidth: isMiniWidth), height: 1)

                Text("ВРЕМЯ")
                    .frame(width: NativeTrackRowMetrics.durationColumnWidth(isMiniWidth: isMiniWidth), alignment: .trailing)
            }
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(YMTheme.fg40)
            .padding(.horizontal, innerPad)
            .padding(.vertical, 6)

            Divider()
                .overlay(YMTheme.border)
                .padding(.horizontal, innerPad)
                .padding(.bottom, 4)
        }
        .padding(.horizontal, horizontalPadding)
    }
}

// MARK: - Height-Measuring SwiftUI Wrapper (Header & Optional Footer)

private struct NativeTableHeightContainer<Content: View>: View {
    let content: Content
    let onHeightChange: @MainActor (CGFloat) -> Void

    var body: some View {
        content
            .frame(maxWidth: .infinity, alignment: .topLeading)
            .fixedSize(horizontal: false, vertical: true)
            .background(
                GeometryReader { proxy in
                    Color.clear
                        .onAppear {
                            onHeightChange(proxy.size.height)
                        }
                        .onChange(of: proxy.size.height) { _, newHeight in
                            onHeightChange(newHeight)
                        }
                }
            )
    }
}

// MARK: - Hybrid Document View (Single Cached NSHostingView + Pure AppKit NSTableView)

@MainActor
public final class NativeTableFlippedDocumentView: NSView {
    public let tableView: NativeTracksNSTableView
    public let footerView: NSView
    public let footerSpinner: NSProgressIndicator
    var headerView: NSView? {
        didSet {
            if let oldValue, oldValue !== headerView {
                oldValue.removeFromSuperview()
            }
            if let headerView, headerView.superview !== self {
                addSubview(headerView)
            }
            updateDocumentLayout()
        }
    }

    var footerContentView: NSView? {
        didSet {
            if let oldValue, oldValue !== footerContentView {
                oldValue.removeFromSuperview()
            }
            if let footerContentView, footerContentView.superview !== self {
                addSubview(footerContentView)
            }
            updateDocumentLayout()
        }
    }

    public var headerHeight: CGFloat = 0 {
        didSet {
            if abs(oldValue - headerHeight) > 0.5 {
                updateDocumentLayout()
            }
        }
    }

    public var footerContentHeight: CGFloat = 0 {
        didSet {
            if abs(oldValue - footerContentHeight) > 0.5 {
                updateDocumentLayout()
            }
        }
    }

    public var footerHeight: CGFloat = 0 {
        didSet {
            if abs(oldValue - footerHeight) > 0.5 {
                updateDocumentLayout()
            }
        }
    }

    public override var isFlipped: Bool { true }
    public override class var isCompatibleWithResponsiveScrolling: Bool { true }

    private static let nullActions: [String: CAAction] = [
        "bounds": NSNull(),
        "position": NSNull(),
        "frame": NSNull(),
        "transform": NSNull()
    ]

    public init(tableView: NativeTracksNSTableView) {
        self.tableView = tableView
        self.footerView = NSView(frame: .zero)
        self.footerSpinner = NSProgressIndicator()
        self.footerSpinner.style = .spinning
        self.footerSpinner.controlSize = .small
        self.footerSpinner.isDisplayedWhenStopped = false
        super.init(frame: .zero)
        wantsLayer = true
        layer?.actions = Self.nullActions
        addSubview(tableView)
        footerView.addSubview(footerSpinner)
        footerView.isHidden = true
        addSubview(footerView)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    public override func prepareContent(in rect: NSRect) {
        super.prepareContent(in: rect)
        guard !tableView.isHidden else { return }
        let tableOverlap = rect.intersection(tableView.frame)
        if !tableOverlap.isNull && !tableOverlap.isEmpty {
            let localRect = CGRect(
                x: tableOverlap.origin.x - tableView.frame.origin.x,
                y: tableOverlap.origin.y - tableView.frame.origin.y,
                width: tableOverlap.width,
                height: tableOverlap.height
            )
            tableView.prepareContent(in: localRect)
        }
    }

    public func updateDocumentLayout(availableWidth: CGFloat? = nil) {
        let width = max(1, availableWidth ?? enclosingScrollView?.contentView.bounds.width ?? bounds.width)
        let rowHeightSum = tableView.totalContentHeight
        let clampedHeaderH = max(0, headerHeight)
        let clampedFooterContentH = max(0, footerContentHeight)
        let totalHeight = max(0, clampedHeaderH + rowHeightSum + clampedFooterContentH + footerHeight)

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }

        if let headerView {
            let targetHeaderFrame = CGRect(x: 0, y: 0, width: width, height: clampedHeaderH)
            if headerView.frame != targetHeaderFrame {
                headerView.frame = targetHeaderFrame
            }
        }

        if rowHeightSum > 0 {
            tableView.isHidden = false
            let targetTableFrame = CGRect(x: 0, y: clampedHeaderH, width: width, height: rowHeightSum)
            if tableView.frame != targetTableFrame {
                tableView.frame = targetTableFrame
            }
            if let col = tableView.tableColumns.first, abs(col.width - width) > 0.5 {
                col.width = width
            }
        } else {
            tableView.isHidden = true
            tableView.frame = CGRect(x: 0, y: clampedHeaderH, width: width, height: 0)
        }

        if let footerContentView {
            let targetFooterFrame = CGRect(x: 0, y: clampedHeaderH + rowHeightSum, width: width, height: clampedFooterContentH)
            if footerContentView.frame != targetFooterFrame {
                footerContentView.frame = targetFooterFrame
            }
        }

        if footerHeight > 0 {
            footerView.isHidden = false
            footerView.frame = CGRect(x: 0, y: clampedHeaderH + rowHeightSum + clampedFooterContentH, width: width, height: footerHeight)
            let spinSize = footerSpinner.intrinsicContentSize
            footerSpinner.frame = CGRect(
                x: floor((width - spinSize.width) * 0.5),
                y: floor((footerHeight - spinSize.height) * 0.5),
                width: spinSize.width,
                height: spinSize.height
            )
            footerSpinner.startAnimation(nil)
        } else {
            footerSpinner.stopAnimation(nil)
            footerView.isHidden = true
            footerView.frame = .zero
        }

        let targetSize = CGSize(width: width, height: totalHeight)
        if abs(bounds.width - targetSize.width) > 0.5 || abs(bounds.height - targetSize.height) > 0.5 {
            setFrameSize(targetSize)
        }
    }

    public override func resizeSubviews(withOldSize oldSize: NSSize) {
        super.resizeSubviews(withOldSize: oldSize)
        updateDocumentLayout(availableWidth: bounds.width)
    }
}

// MARK: - Pure AppKit NSTableView Subclass (Unified Hover, Direct Hit-Test, Context Menu)

@MainActor
public final class NativeTracksNSTableView: NSTableView {
    var hasFixedRowHeight: Bool = true

    var totalContentHeight: CGFloat {
        if hasFixedRowHeight {
            return CGFloat(numberOfRows) * rowHeight
        }
        guard let delegate = self.delegate else { return CGFloat(numberOfRows) * rowHeight }
        var total: CGFloat = 0
        let count = numberOfRows
        for row in 0..<count {
            if let h = delegate.tableView?(self, heightOfRow: row) {
                total += h
            } else {
                total += rowHeight
            }
        }
        return total
    }

    var onMouseEventHover: ((NSEvent?) -> Void)?
    var onRowMouseDown: ((Int, NativeTrackHoverTarget, NSEvent) -> Void)?
    var onContextMenuRequested: ((Int) -> NSMenu?)?

    private var unifiedTrackingArea: NSTrackingArea?

    public override class var isCompatibleWithResponsiveScrolling: Bool { true }
    public override var acceptsFirstResponder: Bool { false }
    public override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    public override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = unifiedTrackingArea {
            removeTrackingArea(existing)
        }
        let area = NSTrackingArea(
            rect: .zero,
            options: [.mouseEnteredAndExited, .mouseMoved, .activeInKeyWindow, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        unifiedTrackingArea = area
    }

    public override func mouseEntered(with event: NSEvent) {
        onMouseEventHover?(event)
    }

    public override func mouseMoved(with event: NSEvent) {
        onMouseEventHover?(event)
    }

    public override func mouseExited(with event: NSEvent) {
        onMouseEventHover?(nil)
    }

    public override func mouseDown(with event: NSEvent) {
        let localPoint = convert(event.locationInWindow, from: nil)
        let row = self.row(at: localPoint)
        guard row >= 0 else {
            defocusActiveTextFieldIfNeeded(in: window)
            return
        }

        let target: NativeTrackHoverTarget
        if let cell = (rowView(atRow: row, makeIfNecessary: false)?.view(atColumn: 0) as? NativeTrackRowCellView) {
            let pointInCell = cell.convert(localPoint, from: self)
            target = cell.hitTestSubTarget(at: pointInCell)
        } else {
            target = .row
        }

        onRowMouseDown?(row, target, event)
    }

    public override func menu(for event: NSEvent) -> NSMenu? {
        let localPoint = convert(event.locationInWindow, from: nil)
        let row = self.row(at: localPoint)
        guard row >= 0 else { return nil }
        return onContextMenuRequested?(row)
    }

    func defocusActiveTextFieldIfNeeded(in window: NSWindow?) {
        guard let targetWindow = window ?? NSApp?.keyWindow ?? NSApp?.mainWindow,
              WindowState.shared.isValidAppWindow(targetWindow),
              targetWindow.firstResponder is NSTextView || targetWindow.firstResponder is NSTextField else {
            return
        }
        targetWindow.makeFirstResponder(nil)
    }
}

// MARK: - SwiftUI NSViewRepresentable Wrapper

/// Hybrid high-FPS track table combining ONE cached SwiftUI `NSHostingView` header
/// with 100% pure AppKit `NativeTrackRowCellView` rows (zero `NSHostingView` per row).
public struct NativeTrackTableView<Header: View, Footer: View>: NSViewRepresentable {
    public let tracks: [YMTrack]
    public let header: Header
    public let footer: Footer
    public let onPlayTrack: (YMTrack) -> Void
    public var onTrackAppear: ((YMTrack) -> Void)? = nil
    public var onLoadMore: (() -> Void)? = nil
    public var onRemoveFromPlaylist: ((YMTrack, Int) -> Void)? = nil
    public var onScrollOffsetChange: ((CGFloat) -> Void)? = nil
    public var chartBadges: [NativeTrackChartBadge]? = nil
    public var showAlbum: Bool = true
    public var isCompactWidth: Bool
    public var isMiniWidth: Bool
    public var themeKey: String
    public var isSelectionMode: Bool = false
    public var externalSelectedIds: Binding<Set<String>>? = nil
    public var horizontalPadding: CGFloat = NativeTrackRowMetrics.defaultHorizontalPadding
    public var topScrollerInset: CGFloat = 0
    public var bottomInset: CGFloat = NativeTrackRowMetrics.playerBarHeight
    public var isLoadingMore: Bool = false

    public init(
        tracks: [YMTrack],
        showAlbum: Bool = true,
        isCompactWidth: Bool,
        isMiniWidth: Bool,
        themeKey: String,
        isSelectionMode: Bool = false,
        externalSelectedIds: Binding<Set<String>>? = nil,
        horizontalPadding: CGFloat = NativeTrackRowMetrics.defaultHorizontalPadding,
        topScrollerInset: CGFloat = 0,
        bottomInset: CGFloat = NativeTrackRowMetrics.playerBarHeight,
        isLoadingMore: Bool = false,
        chartBadges: [NativeTrackChartBadge]? = nil,
        onPlayTrack: @escaping (YMTrack) -> Void,
        onTrackAppear: ((YMTrack) -> Void)? = nil,
        onLoadMore: (() -> Void)? = nil,
        onRemoveFromPlaylist: ((YMTrack, Int) -> Void)? = nil,
        onScrollOffsetChange: ((CGFloat) -> Void)? = nil,
        @ViewBuilder header: () -> Header,
        @ViewBuilder footer: () -> Footer
    ) {
        self.tracks = tracks
        self.header = header()
        self.footer = footer()
        self.showAlbum = showAlbum
        self.isCompactWidth = isCompactWidth
        self.isMiniWidth = isMiniWidth
        self.themeKey = themeKey
        self.isSelectionMode = isSelectionMode
        self.externalSelectedIds = externalSelectedIds
        self.horizontalPadding = horizontalPadding
        self.topScrollerInset = topScrollerInset
        self.bottomInset = bottomInset
        self.isLoadingMore = isLoadingMore
        self.chartBadges = chartBadges
        self.onPlayTrack = onPlayTrack
        self.onTrackAppear = onTrackAppear
        self.onLoadMore = onLoadMore
        self.onRemoveFromPlaylist = onRemoveFromPlaylist
        self.onScrollOffsetChange = onScrollOffsetChange
    }

    public func makeCoordinator() -> NativeTrackTableCoordinator<Header, Footer> {
        NativeTrackTableCoordinator<Header, Footer>()
    }

    public func makeNSView(context: Context) -> NSScrollView {
        let scrollView = NSScrollView()
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.autohidesScrollers = true
        scrollView.borderType = .noBorder
        scrollView.drawsBackground = false
        scrollView.automaticallyAdjustsContentInsets = false
        scrollView.contentInsets = NSEdgeInsets(top: 0, left: 0, bottom: bottomInset, right: 0)
        // AppKit adds `scrollerInsets` on top of `contentInsets`, so bottom stays 0 here to avoid double-insetting.
        scrollView.scrollerInsets = NSEdgeInsets(top: topScrollerInset, left: 0, bottom: 0, right: 0)
        scrollView.contentView.postsBoundsChangedNotifications = true
        scrollView.contentView.postsFrameChangedNotifications = true

        let tableView = NativeTracksNSTableView()
        tableView.headerView = nil
        tableView.style = .plain
        tableView.gridStyleMask = []
        tableView.intercellSpacing = .zero
        tableView.rowHeight = NativeTrackRowMetrics.totalRowHeight
        tableView.usesAutomaticRowHeights = false
        tableView.backgroundColor = .clear
        tableView.selectionHighlightStyle = .none
        tableView.focusRingType = .none
        tableView.allowsEmptySelection = true
        tableView.allowsMultipleSelection = false
        tableView.columnAutoresizingStyle = .firstColumnOnlyAutoresizingStyle

        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("TrackColumn"))
        column.resizingMask = .autoresizingMask
        tableView.addTableColumn(column)

        let documentView = NativeTableFlippedDocumentView(tableView: tableView)
        scrollView.documentView = documentView

        let coord = context.coordinator
        coord.attach(scrollView: scrollView, documentView: documentView, tableView: tableView)
        coord.apply(self)
        return scrollView
    }

    public func updateNSView(_ nsView: NSScrollView, context: Context) {
        context.coordinator.apply(self)
    }

    public static func dismantleNSView(_ nsView: NSScrollView, coordinator: NativeTrackTableCoordinator<Header, Footer>) {
        coordinator.detach()
    }
}

public extension NativeTrackTableView where Footer == EmptyView {
    init(
        tracks: [YMTrack],
        showAlbum: Bool = true,
        isCompactWidth: Bool,
        isMiniWidth: Bool,
        themeKey: String,
        isSelectionMode: Bool = false,
        externalSelectedIds: Binding<Set<String>>? = nil,
        horizontalPadding: CGFloat = NativeTrackRowMetrics.defaultHorizontalPadding,
        topScrollerInset: CGFloat = 0,
        bottomInset: CGFloat = NativeTrackRowMetrics.playerBarHeight,
        isLoadingMore: Bool = false,
        chartBadges: [NativeTrackChartBadge]? = nil,
        onPlayTrack: @escaping (YMTrack) -> Void,
        onTrackAppear: ((YMTrack) -> Void)? = nil,
        onLoadMore: (() -> Void)? = nil,
        onRemoveFromPlaylist: ((YMTrack, Int) -> Void)? = nil,
        onScrollOffsetChange: ((CGFloat) -> Void)? = nil,
        @ViewBuilder header: () -> Header
    ) {
        self.init(
            tracks: tracks,
            showAlbum: showAlbum,
            isCompactWidth: isCompactWidth,
            isMiniWidth: isMiniWidth,
            themeKey: themeKey,
            isSelectionMode: isSelectionMode,
            externalSelectedIds: externalSelectedIds,
            horizontalPadding: horizontalPadding,
            topScrollerInset: topScrollerInset,
            bottomInset: bottomInset,
            isLoadingMore: isLoadingMore,
            chartBadges: chartBadges,
            onPlayTrack: onPlayTrack,
            onTrackAppear: onTrackAppear,
            onLoadMore: onLoadMore,
            onRemoveFromPlaylist: onRemoveFromPlaylist,
            onScrollOffsetChange: onScrollOffsetChange,
            header: header,
            footer: { EmptyView() }
        )
    }
}

// MARK: - Coordinator (O(1) Observations, Diffing, Hover, Hydration, Prefetch)

@MainActor
public final class NativeTrackTableCoordinator<Header: View, Footer: View>: NSObject, NSTableViewDataSource, NSTableViewDelegate {
    private weak var scrollView: NSScrollView?
    private weak var documentView: NativeTableFlippedDocumentView?
    private weak var tableView: NativeTracksNSTableView?
    private var headerHostingView: NSHostingView<NativeTableHeightContainer<Header>>?
    private var footerHostingView: NSHostingView<NativeTableHeightContainer<Footer>>?

    // Configuration snapshots
    private var tracks: [YMTrack] = []
    private var chartBadges: [NativeTrackChartBadge]? = nil
    private var hasAnySpacer: Bool = false
    private var palette: NativeTrackRowPalette = NativeTrackRowPalette(from: YMTheme.palette)
    private var showAlbum: Bool = true
    private var isCompactWidth: Bool = false
    private var isMiniWidth: Bool = false
    private var isSelectionMode: Bool = false
    private var horizontalPadding: CGFloat = NativeTrackRowMetrics.defaultHorizontalPadding
    private var topScrollerInset: CGFloat = 0
    private var bottomInset: CGFloat = NativeTrackRowMetrics.playerBarHeight
    private var isLoadingMore: Bool = false
    private var externalSelectedIds: Binding<Set<String>>? = nil
    private var internalSelectedIds: Set<String> = []
    private var selectionLogic = NativeTrackSelectionLogic()

    // Callbacks
    private var onPlayTrack: ((YMTrack) -> Void)?
    private var onTrackAppear: ((YMTrack) -> Void)?
    private var onLoadMore: (() -> Void)?
    private var onRemoveFromPlaylist: ((YMTrack, Int) -> Void)?
    private var onScrollOffsetChange: ((CGFloat) -> Void)?

    // Hover & scroll state
    private var hoveredRow: Int = -1
    private var hoveredTarget: NativeTrackHoverTarget = .none
    private var isLiveScrolling: Bool = false
    private var isScrollSuppressed: Bool = false
    private var isMenuOpen: Bool = false
    private var isHostVisible: Bool = true
    private var lastClipOriginY: CGFloat = 0
    private var lastReportedScrollY: CGFloat = -999
    private var lastScrollActivityTime: TimeInterval = 0
    private var lastVisibleRowsRange: NSRange = NSRange(location: NSNotFound, length: 0)
    private var scrollSettleTask: Task<Void, Never>? = nil
    private var aiPrefetchTask: Task<Void, Never>? = nil
    private var activeAIPrefetchIds: Set<String> = []
    private var lastLoadMoreTriggerCount: Int = -1

    // Lifecycle & observers
    private var isTornDown: Bool = false
    private var notificationObservers: [any NSObjectProtocol] = []
    private var isObservingPlayback = false
    private var isObservingLikes = false
    private var isObservingTheme = false
    private var offlineObservationGeneration: UInt64 = 0
    private var aiObservationGeneration: UInt64 = 0

    // Local cached state for O(1) diffs
    private var lastObservedTrackId: String? = AudioPlayerEngine.shared.currentTrack?.id
    private var lastObservedIsPlaying: Bool = AudioPlayerEngine.shared.isPlaying

    private var activeSelectedIds: Set<String> {
        externalSelectedIds?.wrappedValue ?? internalSelectedIds
    }

    private func setActiveSelectedIds(_ ids: Set<String>) {
        let previous = activeSelectedIds
        internalSelectedIds = ids
        if let external = externalSelectedIds {
            external.wrappedValue = ids
        }
        refreshSelectionDiff(from: previous, to: ids)
    }

    // MARK: - Attach / Detach

    func attach(
        scrollView: NSScrollView,
        documentView: NativeTableFlippedDocumentView,
        tableView: NativeTracksNSTableView
    ) {
        self.scrollView = scrollView
        self.documentView = documentView
        self.tableView = tableView

        tableView.dataSource = self
        tableView.delegate = self

        tableView.onMouseEventHover = { [weak self] event in
            self?.handleHoverEvent(event)
        }
        tableView.onRowMouseDown = { [weak self] row, target, event in
            self?.handleRowMouseDown(row: row, target: target, event: event)
        }
        tableView.onContextMenuRequested = { [weak self] row in
            self?.buildContextMenu(forRow: row)
        }

        installNotifications(scrollView: scrollView)
        startPlaybackObservation()
        startLikesObservation()
        startThemeObservation()
    }

    func detach() {
        isTornDown = true
        scrollSettleTask?.cancel()
        scrollSettleTask = nil
        aiPrefetchTask?.cancel()
        aiPrefetchTask = nil
        for id in activeAIPrefetchIds {
            TrackAIMetadataStore.shared.cancelPrefetch(trackId: id)
        }
        activeAIPrefetchIds.removeAll()
        for obs in notificationObservers {
            NotificationCenter.default.removeObserver(obs)
        }
        notificationObservers.removeAll()
        tableView?.dataSource = nil
        tableView?.delegate = nil
        tableView?.onMouseEventHover = nil
        tableView?.onRowMouseDown = nil
        tableView?.onContextMenuRequested = nil
        headerHostingView = nil
        footerHostingView = nil
    }

    deinit {
        // NotificationCenter cleanup already happens in dismantleNSView -> detach()
        // because Swift 6 prohibits touching @MainActor properties in deinit.
    }

    // MARK: - Apply SwiftUI Updates

    func apply(_ representable: NativeTrackTableView<Header, Footer>) {
        guard let scrollView, let documentView, let tableView else { return }

        self.onPlayTrack = representable.onPlayTrack
        self.onTrackAppear = representable.onTrackAppear
        self.onLoadMore = representable.onLoadMore
        self.onRemoveFromPlaylist = representable.onRemoveFromPlaylist
        self.onScrollOffsetChange = representable.onScrollOffsetChange
        self.externalSelectedIds = representable.externalSelectedIds

        // Insets (player bar + optional above-player lyrics bar, plus top clearance below sticky bar)
        if abs(self.bottomInset - representable.bottomInset) > 0.5
            || abs(self.topScrollerInset - representable.topScrollerInset) > 0.5 {
            self.bottomInset = representable.bottomInset
            self.topScrollerInset = representable.topScrollerInset
            scrollView.contentInsets = NSEdgeInsets(top: 0, left: 0, bottom: representable.bottomInset, right: 0)
            scrollView.scrollerInsets = NSEdgeInsets(top: representable.topScrollerInset, left: 0, bottom: 0, right: 0)
        }

        // Single cached NSHostingView header — never recreated on scroll or updates.
        let headerContainer = NativeTableHeightContainer(content: representable.header) { [weak self] measuredHeight in
            guard let self, let doc = self.documentView else { return }
            let clamped = max(0, ceil(measuredHeight))
            if abs(doc.headerHeight - clamped) > 0.5 {
                doc.headerHeight = clamped
                self.reevaluateHoverAfterLayout()
            }
        }
        if let hosting = headerHostingView {
            hosting.rootView = headerContainer
        } else {
            let hosting = NSHostingView(rootView: headerContainer)
            hosting.sizingOptions = []
            hosting.wantsLayer = true
            let initialW = max(320, scrollView.contentView.bounds.width)
            hosting.frame = CGRect(x: 0, y: 0, width: initialW, height: 1)
            hosting.layoutSubtreeIfNeeded()
            let initialH = max(0, ceil(hosting.fittingSize.height))
            headerHostingView = hosting
            documentView.headerView = hosting
            documentView.headerHeight = initialH
        }

        // Optional single cached NSHostingView footer (skipped completely when Footer == EmptyView).
        if Footer.self != EmptyView.self {
            let footerContainer = NativeTableHeightContainer(content: representable.footer) { [weak self] measuredHeight in
                guard let self, let doc = self.documentView else { return }
                let clamped = max(0, ceil(measuredHeight))
                if abs(doc.footerContentHeight - clamped) > 0.5 {
                    doc.footerContentHeight = clamped
                }
            }
            if let hosting = footerHostingView {
                hosting.rootView = footerContainer
            } else {
                let hosting = NSHostingView(rootView: footerContainer)
                hosting.sizingOptions = []
                hosting.wantsLayer = true
                let initialW = max(320, scrollView.contentView.bounds.width)
                hosting.frame = CGRect(x: 0, y: 0, width: initialW, height: 1)
                hosting.layoutSubtreeIfNeeded()
                let initialH = max(0, ceil(hosting.fittingSize.height))
                footerHostingView = hosting
                documentView.footerContentView = hosting
                documentView.footerContentHeight = initialH
            }
        }

        // Track layout/theme changes
        let nextPalette = NativeTrackRowPalette(from: YMTheme.palette)
        let themeChanged = (nextPalette.id != self.palette.id)
        let chartBadgesChanged = (self.chartBadges != representable.chartBadges)
        let layoutChanged = (self.showAlbum != representable.showAlbum)
            || (self.isCompactWidth != representable.isCompactWidth)
            || (self.isMiniWidth != representable.isMiniWidth)
            || (self.horizontalPadding != representable.horizontalPadding)
            || chartBadgesChanged
        let selectionModeChanged = (self.isSelectionMode != representable.isSelectionMode)
        let oldSelectedIds = self.internalSelectedIds
        let newSelectedIds = representable.externalSelectedIds?.wrappedValue ?? self.internalSelectedIds

        self.palette = nextPalette
        self.chartBadges = representable.chartBadges
        self.showAlbum = representable.showAlbum
        self.isCompactWidth = representable.isCompactWidth
        self.isMiniWidth = representable.isMiniWidth
        self.horizontalPadding = representable.horizontalPadding
        self.isSelectionMode = representable.isSelectionMode

        // Footer loading indicator
        if self.isLoadingMore != representable.isLoadingMore {
            self.isLoadingMore = representable.isLoadingMore
            documentView.footerHeight = representable.isLoadingMore ? 44 : 0
        }

        // Diff tracks array cleanly
        let oldTracks = self.tracks
        let newTracks = representable.tracks
        let plan = NativeTrackListDiff.compute(old: oldTracks, new: newTracks)

        self.tracks = newTracks
        self.hasAnySpacer = newTracks.contains(where: \.isSpacer)
        tableView.hasFixedRowHeight = !self.hasAnySpacer
        if newTracks.count != lastLoadMoreTriggerCount {
            if newTracks.count > lastLoadMoreTriggerCount {
                lastLoadMoreTriggerCount = -1
            }
        }

        switch plan {
        case .none:
            if themeChanged || layoutChanged || selectionModeChanged {
                reconfigureAllVisibleRows()
            } else if oldSelectedIds != newSelectedIds {
                refreshSelectionDiff(from: oldSelectedIds, to: newSelectedIds)
            }
            self.internalSelectedIds = newSelectedIds
        case .updateIndices(let updated):
            self.internalSelectedIds = newSelectedIds
            if themeChanged || layoutChanged || selectionModeChanged {
                reconfigureAllVisibleRows()
            } else {
                reconfigureVisibleRows(in: updated)
            }
        case .append(let startIndex, let updated):
            self.internalSelectedIds = newSelectedIds
            tableView.beginUpdates()
            let insertRange = startIndex..<newTracks.count
            tableView.insertRows(at: IndexSet(integersIn: insertRange), withAnimation: [])
            tableView.endUpdates()
            if themeChanged || layoutChanged || selectionModeChanged {
                reconfigureAllVisibleRows()
            } else if !updated.isEmpty {
                reconfigureVisibleRows(in: updated)
            }
            documentView.updateDocumentLayout()
            triggerHydrationAndPrefetch(debouncedAI: true)
        case .incremental(let removals, let insertions, let updated):
            self.internalSelectedIds = newSelectedIds
            clearHover()
            tableView.beginUpdates()
            if !removals.isEmpty {
                tableView.removeRows(at: removals, withAnimation: [])
            }
            if !insertions.isEmpty {
                tableView.insertRows(at: insertions, withAnimation: [])
            }
            tableView.endUpdates()
            if themeChanged || layoutChanged || selectionModeChanged {
                reconfigureAllVisibleRows()
            } else {
                // Row numbers shift after insertions/removals; refresh visible rows in place.
                reconfigureVisibleRowIndices()
                if !updated.isEmpty {
                    reconfigureVisibleRows(in: updated)
                }
            }
            documentView.updateDocumentLayout()
            clampScrollOffsetIfNeeded()
            triggerHydrationAndPrefetch(debouncedAI: true)
            reevaluateHoverAfterLayout()
        case .fullReload:
            self.internalSelectedIds = newSelectedIds
            clearHover()
            tableView.reloadData()
            documentView.updateDocumentLayout()
            clampScrollOffsetIfNeeded()
            triggerHydrationAndPrefetch(debouncedAI: false)
            reevaluateHoverAfterLayout()
        }

        if case .none = plan {} else {
            lastVisibleRowsRange = NSRange(location: NSNotFound, length: 0)
            rebindVisibleStateObservations()
        }
        if !isObservingPlayback {
            startPlaybackObservation()
        }
    }

    // MARK: - NSTableViewDataSource

    public func numberOfRows(in tableView: NSTableView) -> Int {
        tracks.count
    }

    // MARK: - NSTableViewDelegate

    public func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
        guard hasAnySpacer, tracks.indices.contains(row), tracks[row].isSpacer else {
            return NativeTrackRowMetrics.totalRowHeight
        }
        return NativeTrackRowMetrics.spacerRowHeight
    }

    public func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool {
        false
    }

    public func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard tracks.indices.contains(row) else { return nil }
        let track = tracks[row]

        if track.isSpacer {
            return NSView(frame: CGRect(x: 0, y: 0, width: tableView.bounds.width, height: NativeTrackRowMetrics.spacerRowHeight))
        }

        if track.isPlaceholder {
            let cell = (tableView.makeView(withIdentifier: NativeTrackPlaceholderCellView.reuseIdentifier, owner: self) as? NativeTrackPlaceholderCellView)
                ?? {
                    let c = NativeTrackPlaceholderCellView()
                    c.identifier = NativeTrackPlaceholderCellView.reuseIdentifier
                    return c
                }()
            cell.configure(
                rowIndex: row,
                palette: palette,
                horizontalPadding: horizontalPadding,
                isMiniWidth: isMiniWidth
            )
            onTrackAppear?(track)
            if row >= tracks.count - 6 {
                triggerLoadMoreIfNeeded()
            }
            return cell
        }

        let cell = (tableView.makeView(withIdentifier: NativeTrackRowCellView.reuseIdentifier, owner: self) as? NativeTrackRowCellView)
            ?? {
                let c = NativeTrackRowCellView()
                c.identifier = NativeTrackRowCellView.reuseIdentifier
                return c
            }()

        configureCell(cell, track: track, row: row)
        return cell
    }

    private func configureCell(_ cell: NativeTrackRowCellView, track: YMTrack, row: Int) {
        let isCurrent = (AudioPlayerEngine.shared.currentTrack?.id == track.id)
        let isPlaying = isCurrent && AudioPlayerEngine.shared.isPlaying
        let isLiked = LikesService.shared.isLiked(trackId: track.id)
        let offlinePhase = OfflineDownloadManager.shared.state(for: track.id).phase
        let aiStore = TrackAIMetadataStore.shared
        let aiStatus = aiStore.isShowingAIBadges ? aiStore.state(for: track.id).status : .unknown
        let hover = (row == hoveredRow && !isScrollSuppressed && !isMenuOpen) ? hoveredTarget : .none
        let badge = chartBadges.flatMap { $0.indices.contains(row) ? $0[row] : nil }

        cell.configure(
            track: track,
            rowIndex: row,
            palette: palette,
            horizontalPadding: horizontalPadding,
            showAlbum: showAlbum,
            isCompactWidth: isCompactWidth,
            isMiniWidth: isMiniWidth,
            isSelected: activeSelectedIds.contains(track.id),
            isSelectionMode: isSelectionMode,
            isCurrentTrack: isCurrent,
            isPlaying: isPlaying,
            isLiked: isLiked,
            offlinePhase: offlinePhase,
            isShowingAIBadges: aiStore.isShowingAIBadges,
            aiStatus: aiStatus,
            hoverTarget: hover,
            isHostVisible: isHostVisible,
            chartBadge: badge
        )
    }

    // MARK: - Visible Row Updates (O(1) by Viewport)

    private func enumerateVisibleTrackCells(_ body: (Int, NativeTrackRowCellView, YMTrack) -> Void) {
        guard let tableView else { return }
        tableView.enumerateAvailableRowViews { rowView, row in
            guard self.tracks.indices.contains(row),
                  let cell = rowView.view(atColumn: 0) as? NativeTrackRowCellView else { return }
            body(row, cell, self.tracks[row])
        }
    }

    private func reconfigureAllVisibleRows() {
        guard let tableView else { return }
        tableView.enumerateAvailableRowViews { rowView, row in
            guard self.tracks.indices.contains(row) else { return }
            let track = self.tracks[row]
            if let cell = rowView.view(atColumn: 0) as? NativeTrackRowCellView {
                self.configureCell(cell, track: track, row: row)
            } else if let placeholder = rowView.view(atColumn: 0) as? NativeTrackPlaceholderCellView {
                placeholder.configure(
                    rowIndex: row,
                    palette: self.palette,
                    horizontalPadding: self.horizontalPadding,
                    isMiniWidth: self.isMiniWidth
                )
            }
        }
    }

    private func reconfigureVisibleRows(in indices: IndexSet) {
        guard let tableView else { return }
        tableView.enumerateAvailableRowViews { rowView, row in
            guard indices.contains(row), self.tracks.indices.contains(row) else { return }
            let track = self.tracks[row]
            if track.isPlaceholder {
                if let placeholder = rowView.view(atColumn: 0) as? NativeTrackPlaceholderCellView {
                    placeholder.configure(
                        rowIndex: row,
                        palette: self.palette,
                        horizontalPadding: self.horizontalPadding,
                        isMiniWidth: self.isMiniWidth
                    )
                } else {
                    tableView.reloadData(forRowIndexes: IndexSet(integer: row), columnIndexes: IndexSet(integer: 0))
                }
            } else if let cell = rowView.view(atColumn: 0) as? NativeTrackRowCellView {
                self.configureCell(cell, track: track, row: row)
            } else {
                // Row transitioned from placeholder -> hydrated real track; swap cell class cleanly.
                tableView.reloadData(forRowIndexes: IndexSet(integer: row), columnIndexes: IndexSet(integer: 0))
            }
        }
    }

    private func reconfigureVisibleRowIndices() {
        guard let tableView else { return }
        tableView.enumerateAvailableRowViews { rowView, row in
            guard self.tracks.indices.contains(row) else { return }
            if let cell = rowView.view(atColumn: 0) as? NativeTrackRowCellView {
                cell.updateRowIndex(row)
            } else if let placeholder = rowView.view(atColumn: 0) as? NativeTrackPlaceholderCellView {
                placeholder.configure(
                    rowIndex: row,
                    palette: self.palette,
                    horizontalPadding: self.horizontalPadding,
                    isMiniWidth: self.isMiniWidth
                )
            }
        }
    }

    private func refreshSelectionDiff(from oldIds: Set<String>, to newIds: Set<String>) {
        let changed = oldIds.symmetricDifference(newIds)
        guard !changed.isEmpty else { return }
        enumerateVisibleTrackCells { _, cell, track in
            if changed.contains(track.id) {
                cell.updateSelectionState(
                    isSelected: newIds.contains(track.id),
                    isSelectionMode: self.isSelectionMode
                )
            }
        }
    }

    private func clampScrollOffsetIfNeeded() {
        guard let scrollView, let documentView else { return }
        let clipView = scrollView.contentView
        let maxY = max(0, documentView.bounds.height + bottomInset - clipView.bounds.height)
        if clipView.bounds.origin.y > maxY {
            clipView.scroll(to: CGPoint(x: clipView.bounds.origin.x, y: maxY))
            scrollView.reflectScrolledClipView(clipView)
            lastClipOriginY = maxY
        }
    }

    // MARK: - O(1) Reactive Service Observations

    private func startPlaybackObservation() {
        guard !isTornDown, !isObservingPlayback else { return }
        isObservingPlayback = true
        let engine = AudioPlayerEngine.shared
        withObservationTracking {
            _ = engine.currentTrack?.id
            _ = engine.isPlaying
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, !self.isTornDown else { return }
                self.isObservingPlayback = false
                let oldTrackId = self.lastObservedTrackId
                let newTrackId = engine.currentTrack?.id
                let newIsPlaying = engine.isPlaying
                let oldIsPlaying = self.lastObservedIsPlaying
                self.lastObservedTrackId = newTrackId
                self.lastObservedIsPlaying = newIsPlaying

                if oldTrackId != newTrackId || oldIsPlaying != newIsPlaying {
                    self.enumerateVisibleTrackCells { _, cell, track in
                        if track.id == oldTrackId || track.id == newTrackId {
                            let isCurrent = (track.id == newTrackId)
                            cell.updatePlaybackState(isCurrentTrack: isCurrent, isPlaying: isCurrent && newIsPlaying)
                        }
                    }
                }
                self.startPlaybackObservation()
            }
        }
    }

    private func startLikesObservation() {
        guard !isTornDown, !isObservingLikes else { return }
        isObservingLikes = true
        let likes = LikesService.shared
        withObservationTracking {
            _ = likes.likedTrackIds
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, !self.isTornDown else { return }
                self.isObservingLikes = false
                self.enumerateVisibleTrackCells { _, cell, track in
                    cell.updateLikeState(isLiked: likes.isLiked(trackId: track.id))
                }
                self.startLikesObservation()
            }
        }
    }

    private func startThemeObservation() {
        guard !isTornDown, !isObservingTheme else { return }
        isObservingTheme = true
        let manager = YMThemeManager.shared
        withObservationTracking {
            _ = manager.resolvedPalette
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, !self.isTornDown else { return }
                self.isObservingTheme = false
                let next = NativeTrackRowPalette(from: manager.resolvedPalette)
                if next.id != self.palette.id {
                    self.palette = next
                    self.enumerateVisibleTrackCells { _, cell, _ in
                        cell.applyTheme(next)
                    }
                }
                self.startThemeObservation()
            }
        }
    }

    private func rebindVisibleStateObservations() {
        guard !isTornDown else { return }
        offlineObservationGeneration &+= 1
        aiObservationGeneration &+= 1
        observeVisibleOfflineStates(generation: offlineObservationGeneration)
        observeVisibleAIStates(generation: aiObservationGeneration)
    }

    private func observeVisibleOfflineStates(generation: UInt64) {
        guard !isTornDown, offlineObservationGeneration == generation, let tableView else { return }
        let offline = OfflineDownloadManager.shared
        let range = tableView.rows(in: tableView.visibleRect)
        let visibleIds: [String] = {
            guard range.location != NSNotFound, range.length > 0 else { return [] }
            let start = max(0, range.location)
            let end = min(tracks.count, range.location + range.length)
            guard start < end else { return [] }
            return tracks[start..<end].compactMap { ($0.isPlaceholder || $0.isSpacer) ? nil : $0.id }
        }()

        withObservationTracking {
            _ = offline.downloadedTrackIds
            for id in visibleIds {
                _ = offline.state(for: id).phase
            }
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, !self.isTornDown, self.offlineObservationGeneration == generation else { return }
                self.enumerateVisibleTrackCells { _, cell, track in
                    cell.updateOfflinePhase(offline.state(for: track.id).phase)
                }
                self.observeVisibleOfflineStates(generation: generation)
            }
        }
    }

    private func observeVisibleAIStates(generation: UInt64) {
        guard !isTornDown, aiObservationGeneration == generation, let tableView else { return }
        let aiStore = TrackAIMetadataStore.shared
        let range = tableView.rows(in: tableView.visibleRect)
        let visibleIds: [String] = {
            guard range.location != NSNotFound, range.length > 0 else { return [] }
            let start = max(0, range.location)
            let end = min(tracks.count, range.location + range.length)
            guard start < end else { return [] }
            return tracks[start..<end].compactMap { ($0.isPlaceholder || $0.isSpacer) ? nil : $0.id }
        }()

        withObservationTracking {
            let showing = aiStore.isShowingAIBadges
            if showing {
                for id in visibleIds {
                    _ = aiStore.state(for: id).status
                }
            }
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, !self.isTornDown, self.aiObservationGeneration == generation else { return }
                let showing = aiStore.isShowingAIBadges
                self.enumerateVisibleTrackCells { _, cell, track in
                    let status = showing ? aiStore.state(for: track.id).status : .unknown
                    cell.updateAIStatus(isShowing: showing, status: status)
                }
                self.observeVisibleAIStates(generation: generation)
            }
        }
    }

    // MARK: - Unified Hover Management (Zero Per-Row Anchors)

    private func handleHoverEvent(_ event: NSEvent?) {
        guard !isScrollSuppressed, !isMenuOpen, let tableView else {
            if event == nil {
                clearHover()
            }
            return
        }
        guard let event else {
            clearHover()
            return
        }
        guard let window = tableView.window, window.isKeyWindow else {
            clearHover()
            return
        }
        resolveHover(in: window, windowPoint: event.locationInWindow)
    }

    private func resolveHoverUnderCurrentCursor() {
        guard !isScrollSuppressed, !isMenuOpen, let tableView,
              let window = tableView.window, window.isVisible, window.isKeyWindow else {
            clearHover()
            return
        }
        let screenPoint = NSEvent.mouseLocation
        guard window.frame.contains(screenPoint) else {
            clearHover()
            return
        }
        let windowPoint = window.convertPoint(fromScreen: screenPoint)
        resolveHover(in: window, windowPoint: windowPoint)
    }

    private func resolveHover(in window: NSWindow, windowPoint: CGPoint) {
        guard let tableView, let contentView = window.contentView else {
            clearHover()
            return
        }

        // Prevent hovering rows tucked underneath PlayerBarView, Equalizer popover, or top controls.
        let hitPoint = contentView.superview?.convert(windowPoint, from: nil) ?? windowPoint
        guard let hitView = contentView.hitTest(hitPoint),
              hitView === tableView || hitView.isDescendant(of: tableView) else {
            clearHover()
            return
        }

        let localPoint = tableView.convert(windowPoint, from: nil)
        let row = tableView.row(at: localPoint)
        guard row >= 0, tracks.indices.contains(row), !tracks[row].isSpacer else {
            clearHover()
            return
        }

        let target: NativeTrackHoverTarget
        if let cell = tableView.rowView(atRow: row, makeIfNecessary: false)?.view(atColumn: 0) as? NativeTrackRowCellView {
            let pointInCell = cell.convert(localPoint, from: tableView)
            target = cell.hitTestSubTarget(at: pointInCell)
        } else {
            target = .row
        }

        setHover(row: row, target: target)
    }

    private func setHover(row: Int, target: NativeTrackHoverTarget) {
        guard row != hoveredRow || target != hoveredTarget else { return }
        let oldRow = hoveredRow
        hoveredRow = row
        hoveredTarget = target

        guard let tableView else { return }
        if oldRow >= 0 && oldRow != row,
           let oldCell = tableView.rowView(atRow: oldRow, makeIfNecessary: false)?.view(atColumn: 0) as? NativeTrackRowCellView {
            oldCell.updateHoverTarget(.none)
        }
        if row >= 0,
           let newCell = tableView.rowView(atRow: row, makeIfNecessary: false)?.view(atColumn: 0) as? NativeTrackRowCellView {
            newCell.updateHoverTarget(target)
        }
    }

    private func clearHover() {
        setHover(row: -1, target: .none)
    }

    private func reevaluateHoverAfterLayout() {
        DispatchQueue.main.async { [weak self] in
            guard let self, !self.isTornDown else { return }
            self.resolveHoverUnderCurrentCursor()
            self.rebindVisibleStateObservations()
            if self.activeAIPrefetchIds.isEmpty && !self.tracks.isEmpty {
                self.triggerHydrationAndPrefetch(debouncedAI: false)
            }
        }
    }

    // MARK: - Clicks & Context Menu

    private func handleRowMouseDown(row: Int, target: NativeTrackHoverTarget, event: NSEvent) {
        guard let tableView, tracks.indices.contains(row) else { return }
        tableView.defocusActiveTextFieldIfNeeded(in: tableView.window)

        let track = tracks[row]
        guard !track.isSpacer else { return }

        if !track.isPlaceholder {
            switch target {
            case .cover:
                if AudioPlayerEngine.shared.currentTrack?.id == track.id {
                    AudioPlayerEngine.shared.togglePlayPause()
                } else {
                    setActiveSelectedIds([track.id])
                    selectionLogic.selectionAnchorId = track.id
                    onPlayTrack?(track)
                }
                return
            case .heart:
                Task { await LikesService.shared.toggleLike(track: track) }
                return
            case .offlineBadge:
                switch OfflineDownloadManager.shared.state(for: track.id).phase {
                case .queued, .downloading:
                    OfflineDownloadManager.shared.cancelDownload(trackId: track.id)
                    return
                default:
                    break
                }
            case .artist(let artistIndex):
                if artistIndex < track.artists.count {
                    let artist = track.artists[artistIndex]
                    NavigationCoordinator.shared.navigate(to: .artist(id: artist.id, name: artist.name))
                    return
                }
            case .album:
                if let album = track.albums.first {
                    NavigationCoordinator.shared.navigate(to: .album(id: album.id, title: album.title))
                    return
                }
            case .none, .row:
                break
            }
        }

        let modifiers = event.modifierFlags
        let result = selectionLogic.handleRowClick(
            tracks: tracks,
            index: row,
            currentSelectedIds: activeSelectedIds,
            isSelectionMode: isSelectionMode,
            isCommandPressed: modifiers.contains(.command),
            isShiftPressed: modifiers.contains(.shift),
            clickCount: event.clickCount,
            timestamp: ProcessInfo.processInfo.systemUptime,
            doubleClickInterval: NSEvent.doubleClickInterval
        )
        setActiveSelectedIds(result.selectedIds)
        if result.shouldPlayTrack {
            onPlayTrack?(track)
        }
    }

    private func resolveContextTracks(for rightClickedTrack: YMTrack) -> [YMTrack] {
        let selected = activeSelectedIds
        guard selected.contains(rightClickedTrack.id), selected.count > 1 else {
            return [rightClickedTrack]
        }
        let ordered = tracks.filter { !$0.isSpacer && selected.contains($0.id) }
        return ordered.isEmpty ? [rightClickedTrack] : ordered
    }

    private func buildContextMenu(forRow row: Int) -> NSMenu? {
        guard tracks.indices.contains(row) else { return nil }
        let track = tracks[row]
        guard !track.isSpacer else { return nil }

        let selectedTracks = resolveContextTracks(for: track)
        let menu = NSMenu()
        let audioEngine = AudioPlayerEngine.shared
        let likesService = LikesService.shared
        let offlineManager = OfflineDownloadManager.shared
        let playlistsService = PlaylistsService.shared
        let coordinator = NavigationCoordinator.shared

        if selectedTracks.count > 1 {
            if audioEngine.isWaveMode {
                menu.addItem(NativeClosureMenuItem(title: "Добавить выбранные (\(selectedTracks.count)) в текущую волну") {
                    Task {
                        await WaveSessionController.shared.addTracksToActiveWave(selectedTracks)
                    }
                })
            } else {
                menu.addItem(NativeClosureMenuItem(title: "Запустить Мою волну с выбранными (\(selectedTracks.count))") {
                    Task {
                        await WaveSessionController.shared.startWaveWithTracksAsLiked(selectedTracks)
                    }
                })
            }
            menu.addItem(NativeClosureMenuItem(title: "Добавить выбранные (\(selectedTracks.count)) в конец очереди") {
                Task {
                    let resolved = await likesService.resolveTracks(selectedTracks)
                    if !resolved.isEmpty {
                        audioEngine.addToQueue(resolved)
                    }
                }
            })
            menu.addItem(NativeClosureMenuItem(title: "Скачать выбранные (\(selectedTracks.count)) для оффлайна") {
                Task {
                    let resolved = await likesService.resolveTracks(selectedTracks)
                    if !resolved.isEmpty {
                        offlineManager.enqueueDownloads(tracks: resolved)
                    }
                }
            })
            return menu
        }

        // Single-track menu (full parity with TrackTableView)
        menu.addItem(NativeClosureMenuItem(title: "Воспроизвести сейчас") { [weak self] in
            self?.setActiveSelectedIds([track.id])
            self?.selectionLogic.selectionAnchorId = track.id
            self?.onPlayTrack?(track)
        })
        menu.addItem(NativeClosureMenuItem(title: "Воспроизвести следующим") {
            audioEngine.insertNext(track)
        })
        menu.addItem(NativeClosureMenuItem(title: "Добавить в конец очереди") {
            audioEngine.addToQueue([track])
        })
        menu.addItem(.separator())

        if audioEngine.isWaveMode {
            menu.addItem(NativeClosureMenuItem(title: "Добавить в текущую волну") {
                Task {
                    await WaveSessionController.shared.addTracksToActiveWave([track])
                }
            })
        }
        menu.addItem(NativeClosureMenuItem(title: "Запустить Мою волну по треку") {
            audioEngine.startWave(forTrack: track)
        })
        for artist in track.artists {
            menu.addItem(NativeClosureMenuItem(title: "Перейти к исполнителю: \(artist.name)") {
                coordinator.navigate(to: .artist(id: artist.id, name: artist.name))
            })
        }
        if let album = track.albums.first {
            menu.addItem(NativeClosureMenuItem(title: "Перейти к альбому: \(album.title)") {
                coordinator.navigate(to: .album(id: album.id, title: album.title))
            })
        }
        menu.addItem(NativeClosureMenuItem(title: "Показать текст песни") {
            coordinator.showLyrics(for: track)
        })
        menu.addItem(.separator())

        // Dynamic "Добавить в плейлист" submenu
        let playlistItem = NSMenuItem(title: "Добавить в плейлист", action: nil, keyEquivalent: "")
        let playlistSubmenu = NSMenu()
        playlistSubmenu.addItem(NativeClosureMenuItem(title: "Новый плейлист...", symbolName: "plus") {
            playlistsService.presentQuickCreate(with: track)
        })
        if !playlistsService.playlists.isEmpty {
            playlistSubmenu.addItem(.separator())
            for playlist in playlistsService.playlists {
                playlistSubmenu.addItem(NativeClosureMenuItem(title: playlist.title) {
                    Task {
                        do {
                            _ = try await playlistsService.addTracks([track], to: playlist)
                            playlistsService.showToast("Добавлено в «\(playlist.title)»")
                        } catch {
                            playlistsService.showToast("Ошибка добавления: \(error.localizedDescription)")
                        }
                    }
                })
            }
        }
        playlistItem.submenu = playlistSubmenu
        menu.addItem(playlistItem)

        if let onRemoveFromPlaylist {
            menu.addItem(NativeClosureMenuItem(title: "Удалить из плейлиста", isDestructive: true) {
                onRemoveFromPlaylist(track, row)
            })
        }

        // Offline action
        switch offlineManager.state(for: track.id).phase {
        case .notDownloaded, .failed:
            menu.addItem(NativeClosureMenuItem(title: "Скачать для оффлайна") {
                offlineManager.enqueueDownload(track: track)
            })
        case .queued, .downloading, .encrypting:
            menu.addItem(NativeClosureMenuItem(title: "Отменить скачивание") {
                offlineManager.cancelDownload(trackId: track.id)
            })
        case .downloaded:
            menu.addItem(NativeClosureMenuItem(title: "Удалить из скачанного", isDestructive: true) {
                Task {
                    await offlineManager.deleteDownload(trackId: track.id)
                }
            })
        }

        // Like toggle
        let isLiked = likesService.isLiked(trackId: track.id)
        menu.addItem(NativeClosureMenuItem(title: isLiked ? "Удалить из Мне нравится" : "Добавить в Мне нравится") {
            Task {
                await likesService.toggleLike(track: track)
            }
        })

        // AI Credits info line
        let aiStore = TrackAIMetadataStore.shared
        if aiStore.isShowingAIBadges {
            let status = aiStore.state(for: track.id).status
            if status.isAIGenerated, let detail = status.detailText {
                menu.addItem(.separator())
                menu.addItem(NativeClosureMenuItem(title: detail, symbolName: "cpu", isEnabled: false) {})
            }
        }

        return menu
    }

    // MARK: - Notifications (Strict Swift 6 ObjectIdentifier Extraction)

    private func installNotifications(scrollView: NSScrollView) {
        let center = NotificationCenter.default
        let clipView = scrollView.contentView
        let scrollViewId = ObjectIdentifier(scrollView)
        lastClipOriginY = clipView.bounds.origin.y

        notificationObservers.append(center.addObserver(
            forName: NSView.boundsDidChangeNotification,
            object: clipView,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.handleScrollBoundsChanged()
            }
        })

        notificationObservers.append(center.addObserver(
            forName: NSView.frameDidChangeNotification,
            object: clipView,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.documentView?.updateDocumentLayout()
            }
        })

        notificationObservers.append(center.addObserver(
            forName: NSScrollView.willStartLiveScrollNotification,
            object: scrollView,
            queue: .main
        ) { [weak self] note in
            let objId = note.object.map { ObjectIdentifier($0 as AnyObject) }
            MainActor.assumeIsolated {
                guard let self, objId == scrollViewId else { return }
                self.isLiveScrolling = true
                self.beginScrollSuppression()
            }
        })

        notificationObservers.append(center.addObserver(
            forName: NSScrollView.didEndLiveScrollNotification,
            object: scrollView,
            queue: .main
        ) { [weak self] note in
            let objId = note.object.map { ObjectIdentifier($0 as AnyObject) }
            MainActor.assumeIsolated {
                guard let self, objId == scrollViewId else { return }
                self.isLiveScrolling = false
                self.scheduleScrollSettle(delaySeconds: 0.035)
            }
        })

        notificationObservers.append(center.addObserver(
            forName: NSMenu.didBeginTrackingNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.isMenuOpen = true
                self.clearHover()
            }
        })

        notificationObservers.append(center.addObserver(
            forName: NSMenu.didEndTrackingNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.isMenuOpen = false
                self.reevaluateHoverAfterLayout()
            }
        })

        notificationObservers.append(center.addObserver(
            forName: NSWindow.didResignKeyNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            let winId = note.object.map { ObjectIdentifier($0 as AnyObject) }
            MainActor.assumeIsolated {
                guard let self else { return }
                if let win = self.tableView?.window, winId == ObjectIdentifier(win) {
                    self.clearHover()
                }
            }
        })

        notificationObservers.append(center.addObserver(
            forName: NSWindow.didBecomeKeyNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            let winId = note.object.map { ObjectIdentifier($0 as AnyObject) }
            MainActor.assumeIsolated {
                guard let self, let win = self.tableView?.window, winId == ObjectIdentifier(win) else { return }
                win.acceptsMouseMovedEvents = true
                self.updateHostVisibility()
                self.reevaluateHoverAfterLayout()
            }
        })

        notificationObservers.append(center.addObserver(
            forName: NSWindow.didChangeOcclusionStateNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            let winId = note.object.map { ObjectIdentifier($0 as AnyObject) }
            MainActor.assumeIsolated {
                guard let self, let win = self.tableView?.window, winId == ObjectIdentifier(win) else { return }
                self.updateHostVisibility()
            }
        })

        notificationObservers.append(center.addObserver(
            forName: NSWindow.didMiniaturizeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.updateHostVisibility()
            }
        })

        notificationObservers.append(center.addObserver(
            forName: NSWindow.didDeminiaturizeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.updateHostVisibility()
            }
        })

        notificationObservers.append(center.addObserver(
            forName: NSApplication.didHideNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.updateHostVisibility()
            }
        })

        notificationObservers.append(center.addObserver(
            forName: NSApplication.didUnhideNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.updateHostVisibility()
            }
        })
    }

    private func updateHostVisibility() {
        let visible: Bool
        if let window = tableView?.window,
           !(NSApp?.isHidden ?? false),
           !window.isMiniaturized {
            visible = window.occlusionState.contains(.visible)
        } else {
            visible = false
        }
        guard isHostVisible != visible else { return }
        isHostVisible = visible
        enumerateVisibleTrackCells { _, cell, _ in
            cell.updateHostVisibility(visible)
        }
    }

    private func handleScrollBoundsChanged() {
        guard let scrollView else { return }
        let originY = scrollView.contentView.bounds.origin.y
        if abs(originY - lastReportedScrollY) > 0.25 {
            lastReportedScrollY = originY
            onScrollOffsetChange?(originY)
        }

        guard abs(originY - lastClipOriginY) > 0.5 else { return }
        lastClipOriginY = originY

        beginScrollSuppression()
        if !isLiveScrolling {
            scheduleScrollSettle(delaySeconds: 0.035)
        }
        // Skip task allocation & prefetch churn during elastic bounce when visible rows are unchanged.
        if let tableView, !tracks.isEmpty {
            let currentRange = tableView.rows(in: tableView.visibleRect)
            if currentRange != lastVisibleRowsRange {
                lastVisibleRowsRange = currentRange
                triggerHydrationAndPrefetch(debouncedAI: true, knownRange: currentRange)
            }
        }
    }

    private func beginScrollSuppression() {
        lastScrollActivityTime = ProcessInfo.processInfo.systemUptime
        if !isScrollSuppressed {
            isScrollSuppressed = true
            clearHover()
        }
    }

    private func scheduleScrollSettle(delaySeconds: TimeInterval) {
        lastScrollActivityTime = ProcessInfo.processInfo.systemUptime
        guard scrollSettleTask == nil else { return }
        scrollSettleTask = Task { @MainActor [weak self] in
            while let self, !Task.isCancelled {
                let elapsed = ProcessInfo.processInfo.systemUptime - self.lastScrollActivityTime
                let remaining = delaySeconds - elapsed
                if remaining <= 0.002 {
                    break
                }
                let ns = UInt64(max(1_000_000, remaining * 1_000_000_000))
                try? await Task.sleep(nanoseconds: ns)
            }
            guard let self, !Task.isCancelled else { return }
            self.scrollSettleTask = nil
            guard !self.isLiveScrolling else { return }
            self.isScrollSuppressed = false
            self.resolveHoverUnderCurrentCursor()
            self.rebindVisibleStateObservations()
        }
    }

    // MARK: - Scroll-Driven Hydration & Debounced AI Prefetch

    private func triggerHydrationAndPrefetch(debouncedAI: Bool, knownRange: NSRange? = nil) {
        guard let tableView, !tracks.isEmpty else { return }
        let range = knownRange ?? tableView.rows(in: tableView.visibleRect)
        lastVisibleRowsRange = range
        guard range.location != NSNotFound, range.length > 0 else { return }

        let buffer = 12
        let start = max(0, range.location)
        let end = min(tracks.count, range.location + range.length + buffer)

        // Hydrate visible + buffered placeholders right away.
        for i in start..<end {
            if tracks[i].isPlaceholder {
                onTrackAppear?(tracks[i])
            }
        }

        if end >= tracks.count - 6 {
            triggerLoadMoreIfNeeded()
        }

        // Debounce AI credits prefetch so fast flicks never churn MainActor or network queue.
        aiPrefetchTask?.cancel()
        let delay: UInt64 = debouncedAI ? 120_000_000 : 0
        aiPrefetchTask = Task { @MainActor [weak self] in
            if delay > 0 {
                try? await Task.sleep(nanoseconds: delay)
            }
            guard let self, !Task.isCancelled, let tableView = self.tableView else { return }
            self.aiPrefetchTask = nil
            let currentRange = tableView.rows(in: tableView.visibleRect)
            guard currentRange.location != NSNotFound, currentRange.length > 0 else { return }
            let vStart = max(0, currentRange.location)
            let vEnd = min(self.tracks.count, currentRange.location + currentRange.length)
            guard vStart < vEnd else { return }

            var visibleIds = Set<String>()
            visibleIds.reserveCapacity(vEnd - vStart)
            for i in vStart..<vEnd {
                let t = self.tracks[i]
                if !t.isPlaceholder && !t.isSpacer {
                    visibleIds.insert(t.id)
                }
            }

            let store = TrackAIMetadataStore.shared
            for staleId in self.activeAIPrefetchIds where !visibleIds.contains(staleId) {
                store.cancelPrefetch(trackId: staleId)
            }
            for id in visibleIds where !self.activeAIPrefetchIds.contains(id) {
                store.prefetch(trackId: id)
            }
            self.activeAIPrefetchIds = visibleIds
        }
    }

    private func triggerLoadMoreIfNeeded() {
        guard lastLoadMoreTriggerCount != tracks.count else { return }
        lastLoadMoreTriggerCount = tracks.count
        onLoadMore?()
    }
}
