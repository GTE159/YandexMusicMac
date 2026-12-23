import AppKit
import QuartzCore

// MARK: - Pure AppKit Track Row Cell

/// 100% pure AppKit track row cell with ZERO `NSHostingView` and ZERO AutoLayout constraints.
/// All geometry is computed directly in `layout()` for rock-solid scrolling on macOS 14/15+.
@MainActor
public final class NativeTrackRowCellView: NSTableCellView {
    public static let reuseIdentifier = NSUserInterfaceItemIdentifier("NativeTrackRowCellView")

    private struct EqualizerBarSpec {
        let minScale: CGFloat
        let maxScale: CGFloat
        let duration: CFTimeInterval
    }

    private static let eqSpecs: [EqualizerBarSpec] = [
        EqualizerBarSpec(minScale: 0.25, maxScale: 0.95, duration: 0.42),
        EqualizerBarSpec(minScale: 0.40, maxScale: 0.70, duration: 0.65),
        EqualizerBarSpec(minScale: 0.20, maxScale: 1.00, duration: 0.35),
        EqualizerBarSpec(minScale: 0.35, maxScale: 0.85, duration: 0.52)
    ]

    private static let eqBarWidth: CGFloat = 2.5
    private static let eqBarSpacing: CGFloat = 2.0
    private static let eqMaxHeight: CGFloat = 15.0
    private static let eqMinHeight: CGFloat = 3.0
    private static let maxArtistLinks = 4

    // Card background (pure CALayer, zero implicit animations)
    private let cardLayer = CALayer()

    // Leading index / chart rank + shift indicator / checkbox
    private let indexLabel = NSTextField(labelWithString: "")
    private let chartShiftImageView = NSImageView()
    private let chartShiftLabel = NSTextField(labelWithString: "")
    private let checkboxImageView = NSImageView()

    // Cover & playback/hover overlays (explicit subview z-order guarantees overlay stays on top across macOS 14/15/27)
    private let coverContainer = NSView()
    private let coverPlaceholderIcon = NSImageView()
    private let coverImageView = NSView()
    private let coverImageLayer = CALayer()
    private let coverOverlayView = NSView()
    private let coverActionImageView = NSImageView()
    private let equalizerHostView = NSView()
    private let equalizerBarLayers: [CALayer] = (0..<4).map { _ in CALayer() }

    // Title + inline badges
    private let titleLabel = NSTextField(labelWithString: "")
    private let offlineIconView = NSImageView()
    private let offlineRingLayer = CAShapeLayer()
    private let offlineRingTrackLayer = CAShapeLayer()
    private let offlineRingContainer = NSView()
    private var encryptingSpinner: NSProgressIndicator? = nil

    private let aiBadgeView = NSView()
    private let aiBadgeIconView = NSImageView()
    private let aiBadgeLabel = NSTextField(labelWithString: "")

    // Clickable artists (up to 4) + separators (up to 3)
    private let artistLabels: [NSTextField] = (0..<maxArtistLinks).map { _ in NSTextField(labelWithString: "") }
    private let artistSeparators: [NSTextField] = (0..<(maxArtistLinks - 1)).map { _ in NSTextField(labelWithString: "•") }
    private var visibleArtistCount: Int = 0
    private var artistHitRects: [CGRect] = Array(repeating: .zero, count: maxArtistLinks)

    // Album link
    private let albumLabel = NSTextField(labelWithString: "")
    private var albumHitRect: CGRect = .zero

    // Heart button
    private let heartImageView = NSImageView()
    private var heartHitRect: CGRect = .zero

    // Duration
    private let durationLabel = NSTextField(labelWithString: "")

    // Cached state
    private(set) var boundTrack: YMTrack? = nil
    private(set) var boundRowIndex: Int = -1
    private var chartBadge: NativeTrackChartBadge? = nil
    private var palette: NativeTrackRowPalette = NativeTrackRowPalette(from: .graphite)
    private var horizontalPadding: CGFloat = NativeTrackRowMetrics.defaultHorizontalPadding
    private var showAlbum: Bool = true
    private var isCompactWidth: Bool = false
    private var isMiniWidth: Bool = false
    private var isSelected: Bool = false
    private var isSelectionMode: Bool = false
    private var isCurrentTrack: Bool = false
    private var isPlaying: Bool = false
    private var isLiked: Bool = false
    private var offlinePhase: TrackOfflinePhase = .notDownloaded
    private var isShowingAIBadges: Bool = true
    private var aiStatus: YMAIGenerationStatus = .unknown
    private var hoverTarget: NativeTrackHoverTarget = .none
    private var isHostVisible: Bool = true
    private var isEqualizerAnimating: Bool = false

    // Async cover state
    private var currentCoverUri: String? = nil
    private var hasAppliedCoverForUri: Bool = false
    private var coverTask: Task<Void, Never>? = nil
    private var coverGeneration: UInt64 = 0

    // Dirty tracking for minimal text/image churn
    private var lastAppliedArtistUnderlineIndex: Int? = nil
    private var lastAppliedAlbumUnderline: Bool = false
    private var lastAppliedThemeId: String = ""
    private var lastAppliedOfflineKind: Int = -1
    private var lastAppliedAIKey: String = ""
    private var lastAppliedHeartState: Int = -1
    private var lastAppliedCheckboxState: Int = -1

    public override var isFlipped: Bool { true }

    public override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.masksToBounds = false
        layer?.actions = Self.nullActions

        setupLayersAndSubviews()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        coverTask?.cancel()
    }

    private static let nullActions: [String: CAAction] = [
        "position": NSNull(),
        "bounds": NSNull(),
        "frame": NSNull(),
        "transform": NSNull(),
        "backgroundColor": NSNull(),
        "borderColor": NSNull(),
        "borderWidth": NSNull(),
        "cornerRadius": NSNull(),
        "contents": NSNull(),
        "hidden": NSNull(),
        "opacity": NSNull(),
        "strokeEnd": NSNull(),
        "strokeColor": NSNull(),
        "path": NSNull()
    ]

    private func setupLayersAndSubviews() {
        // Card layer
        cardLayer.cornerRadius = NativeTrackRowMetrics.cardCornerRadius
        cardLayer.cornerCurve = .continuous
        cardLayer.actions = Self.nullActions
        layer?.addSublayer(cardLayer)

        // Index label
        indexLabel.alignment = .center
        indexLabel.lineBreakMode = .byTruncatingTail
        indexLabel.maximumNumberOfLines = 1
        indexLabel.usesSingleLineMode = true
        indexLabel.isSelectable = false
        indexLabel.isEditable = false
        addSubview(indexLabel)

        // Chart shift indicators (used only when `chartBadge != nil`)
        chartShiftImageView.imageScaling = .scaleProportionallyDown
        chartShiftImageView.isHidden = true
        addSubview(chartShiftImageView)

        chartShiftLabel.alignment = .center
        chartShiftLabel.maximumNumberOfLines = 1
        chartShiftLabel.usesSingleLineMode = true
        chartShiftLabel.isSelectable = false
        chartShiftLabel.isEditable = false
        chartShiftLabel.isHidden = true
        addSubview(chartShiftLabel)

        // Checkbox icon (selection mode)
        checkboxImageView.imageScaling = .scaleProportionallyDown
        checkboxImageView.isHidden = true
        addSubview(checkboxImageView)

        // Cover container with deterministic subview z-order:
        // placeholder -> coverImageView -> coverOverlayView (coverActionImageView + equalizerHostView)
        coverContainer.wantsLayer = true
        coverContainer.layer?.cornerRadius = NativeTrackRowMetrics.coverCornerRadius
        coverContainer.layer?.cornerCurve = .continuous
        coverContainer.layer?.masksToBounds = true
        coverContainer.layer?.actions = Self.nullActions
        addSubview(coverContainer)

        coverPlaceholderIcon.image = NativeTrackRowSymbols.symbol(name: "music.note", pointSize: 16, weight: .regular)
        coverPlaceholderIcon.imageScaling = .scaleProportionallyDown
        coverPlaceholderIcon.frame = CGRect(x: 0, y: 0, width: NativeTrackRowMetrics.coverSize, height: NativeTrackRowMetrics.coverSize)
        coverContainer.addSubview(coverPlaceholderIcon)

        coverImageView.wantsLayer = true
        coverImageView.layer?.actions = Self.nullActions
        coverImageLayer.contentsGravity = .resizeAspectFill
        coverImageLayer.masksToBounds = true
        coverImageLayer.actions = Self.nullActions
        coverImageView.layer?.addSublayer(coverImageLayer)
        coverContainer.addSubview(coverImageView)

        coverOverlayView.wantsLayer = true
        coverOverlayView.layer?.actions = Self.nullActions
        coverOverlayView.isHidden = true
        coverContainer.addSubview(coverOverlayView)

        coverActionImageView.imageScaling = .scaleProportionallyDown
        coverActionImageView.isHidden = true
        coverOverlayView.addSubview(coverActionImageView)

        // Pure CALayer equalizer inside unflipped equalizerHostView (y = 0 is bottom, matches YMPlayingEqualizerView).
        equalizerHostView.wantsLayer = true
        equalizerHostView.layer?.actions = Self.nullActions
        equalizerHostView.isHidden = true
        for (i, bar) in equalizerBarLayers.enumerated() {
            bar.anchorPoint = CGPoint(x: 0.5, y: 0.0)
            bar.bounds = CGRect(x: 0, y: 0, width: Self.eqBarWidth, height: Self.eqMaxHeight)
            bar.position = CGPoint(
                x: CGFloat(i) * (Self.eqBarWidth + Self.eqBarSpacing) + Self.eqBarWidth * 0.5,
                y: 0
            )
            bar.cornerRadius = Self.eqBarWidth * 0.5
            bar.actions = Self.nullActions
            equalizerHostView.layer?.addSublayer(bar)
        }
        coverOverlayView.addSubview(equalizerHostView)

        // Title
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.maximumNumberOfLines = 1
        titleLabel.usesSingleLineMode = true
        titleLabel.isSelectable = false
        titleLabel.isEditable = false
        addSubview(titleLabel)

        // Offline badge views
        offlineIconView.imageScaling = .scaleProportionallyDown
        offlineIconView.isHidden = true
        addSubview(offlineIconView)

        offlineRingContainer.wantsLayer = true
        offlineRingContainer.isHidden = true
        offlineRingTrackLayer.fillColor = nil
        offlineRingTrackLayer.lineWidth = 1.6
        offlineRingTrackLayer.actions = Self.nullActions
        offlineRingLayer.fillColor = nil
        offlineRingLayer.lineWidth = 1.6
        offlineRingLayer.lineCap = .round
        offlineRingLayer.actions = Self.nullActions
        let ringBounds = CGRect(x: 0, y: 0, width: 12, height: 12)
        let ringCenter = CGPoint(x: 6, y: 6)
        let ringPath = CGMutablePath()
        // Unflipped Quartz coords: +pi/2 is 12 o'clock; clockwise = true sweeps clockwise.
        ringPath.addArc(center: ringCenter, radius: 5.0, startAngle: .pi / 2, endAngle: -.pi * 1.5, clockwise: true)
        offlineRingTrackLayer.frame = ringBounds
        offlineRingTrackLayer.path = ringPath
        offlineRingLayer.frame = ringBounds
        offlineRingLayer.path = ringPath
        offlineRingContainer.layer?.addSublayer(offlineRingTrackLayer)
        offlineRingContainer.layer?.addSublayer(offlineRingLayer)
        addSubview(offlineRingContainer)

        // AI Badge capsule
        aiBadgeView.wantsLayer = true
        aiBadgeView.layer?.cornerCurve = .continuous
        aiBadgeView.layer?.borderWidth = 0.75
        aiBadgeView.layer?.actions = Self.nullActions
        aiBadgeView.isHidden = true
        aiBadgeIconView.image = NativeTrackRowSymbols.symbol(name: "cpu", pointSize: 8.5, weight: .semibold)
        aiBadgeIconView.imageScaling = .scaleProportionallyDown
        aiBadgeView.addSubview(aiBadgeIconView)
        aiBadgeLabel.font = .systemFont(ofSize: 9, weight: .bold)
        aiBadgeLabel.maximumNumberOfLines = 1
        aiBadgeLabel.usesSingleLineMode = true
        aiBadgeLabel.isSelectable = false
        aiBadgeLabel.isEditable = false
        aiBadgeView.addSubview(aiBadgeLabel)
        addSubview(aiBadgeView)

        // Artist links & separators
        for label in artistLabels {
            label.font = .systemFont(ofSize: 12, weight: .regular)
            label.lineBreakMode = .byTruncatingTail
            label.maximumNumberOfLines = 1
            label.usesSingleLineMode = true
            label.isSelectable = false
            label.isEditable = false
            label.isHidden = true
            addSubview(label)
        }
        for sep in artistSeparators {
            sep.font = .systemFont(ofSize: 8, weight: .regular)
            sep.stringValue = "•"
            sep.lineBreakMode = .byClipping
            sep.maximumNumberOfLines = 1
            sep.usesSingleLineMode = true
            sep.isSelectable = false
            sep.isEditable = false
            sep.isHidden = true
            addSubview(sep)
        }

        // Album link
        albumLabel.font = .systemFont(ofSize: 12, weight: .regular)
        albumLabel.lineBreakMode = .byTruncatingTail
        albumLabel.maximumNumberOfLines = 1
        albumLabel.usesSingleLineMode = true
        albumLabel.isSelectable = false
        albumLabel.isEditable = false
        albumLabel.isHidden = true
        addSubview(albumLabel)

        // Heart button
        heartImageView.wantsLayer = true
        heartImageView.imageScaling = .scaleProportionallyDown
        heartImageView.layer?.actions = Self.nullActions
        addSubview(heartImageView)

        // Duration label
        durationLabel.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
        durationLabel.alignment = .right
        durationLabel.maximumNumberOfLines = 1
        durationLabel.usesSingleLineMode = true
        durationLabel.isSelectable = false
        durationLabel.isEditable = false
        addSubview(durationLabel)
    }

    public override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        updateBackingScale()
        updateEqualizerAnimation()
    }

    public override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        updateBackingScale()
    }

    private func updateBackingScale() {
        let scale = window?.backingScaleFactor ?? 2.0
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer?.contentsScale = scale
        cardLayer.contentsScale = scale
        coverImageLayer.contentsScale = scale
        coverOverlayView.layer?.contentsScale = scale
        offlineRingLayer.contentsScale = scale
        offlineRingTrackLayer.contentsScale = scale
        equalizerHostView.layer?.contentsScale = scale
        for bar in equalizerBarLayers {
            bar.contentsScale = scale
        }
        CATransaction.commit()
    }

    public override func prepareForReuse() {
        super.prepareForReuse()
        coverTask?.cancel()
        coverTask = nil
        coverGeneration &+= 1
        currentCoverUri = nil
        hasAppliedCoverForUri = false
        boundTrack = nil
        boundRowIndex = -1
        chartBadge = nil
        chartShiftImageView.isHidden = true
        chartShiftLabel.isHidden = true
        hoverTarget = .none
        isCurrentTrack = false
        isPlaying = false
        isSelected = false
        lastAppliedArtistUnderlineIndex = nil
        lastAppliedAlbumUnderline = false
        lastAppliedOfflineKind = -1
        lastAppliedAIKey = ""
        lastAppliedHeartState = -1
        lastAppliedCheckboxState = -1
        stopEqualizerAnimations()

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        coverImageLayer.contents = nil
        CATransaction.commit()

        coverOverlayView.isHidden = true
        equalizerHostView.isHidden = true
        coverActionImageView.isHidden = true
        coverPlaceholderIcon.isHidden = false
        encryptingSpinner?.stopAnimation(nil)
        encryptingSpinner?.isHidden = true
        offlineIconView.isHidden = true
        offlineRingContainer.isHidden = true
        aiBadgeView.isHidden = true
        toolTip = nil
    }

    // MARK: - Full Configuration

    public func configure(
        track: YMTrack,
        rowIndex: Int,
        palette: NativeTrackRowPalette,
        horizontalPadding: CGFloat,
        showAlbum: Bool,
        isCompactWidth: Bool,
        isMiniWidth: Bool,
        isSelected: Bool,
        isSelectionMode: Bool,
        isCurrentTrack: Bool,
        isPlaying: Bool,
        isLiked: Bool,
        offlinePhase: TrackOfflinePhase,
        isShowingAIBadges: Bool,
        aiStatus: YMAIGenerationStatus,
        hoverTarget: NativeTrackHoverTarget,
        isHostVisible: Bool,
        chartBadge: NativeTrackChartBadge? = nil
    ) {
        let themeChanged = lastAppliedThemeId != palette.id
        let chartModeChanged = (self.chartBadge != chartBadge)
        let layoutChanged = self.horizontalPadding != horizontalPadding
            || self.showAlbum != showAlbum
            || self.isCompactWidth != isCompactWidth
            || self.isMiniWidth != isMiniWidth
            || (self.chartBadge == nil) != (chartBadge == nil)
        let trackChanged = boundTrack?.id != track.id || boundTrack?.displayTitle != track.displayTitle

        self.boundTrack = track
        self.boundRowIndex = rowIndex
        self.chartBadge = chartBadge
        self.palette = palette
        self.horizontalPadding = horizontalPadding
        self.showAlbum = showAlbum
        self.isCompactWidth = isCompactWidth
        self.isMiniWidth = isMiniWidth
        self.isSelected = isSelected
        self.isSelectionMode = isSelectionMode
        self.isCurrentTrack = isCurrentTrack
        self.isPlaying = isCurrentTrack && isPlaying
        self.isLiked = isLiked
        self.offlinePhase = offlinePhase
        self.isShowingAIBadges = isShowingAIBadges
        self.aiStatus = aiStatus
        self.hoverTarget = hoverTarget
        self.isHostVisible = isHostVisible

        if themeChanged {
            lastAppliedThemeId = palette.id
            lastAppliedHeartState = -1
            lastAppliedCheckboxState = -1
            lastAppliedOfflineKind = -1
            lastAppliedAIKey = ""
            lastAppliedArtistUnderlineIndex = nil
            lastAppliedAlbumUnderline = false
            applyThemeStaticColors()
        }

        // Index / selection checkbox
        updateLeadingState()

        // Title
        titleLabel.stringValue = track.displayTitle
        titleLabel.font = .systemFont(ofSize: 13, weight: isCurrentTrack ? .bold : .medium)
        titleLabel.textColor = isCurrentTrack ? palette.accent : palette.fg

        // Artists
        updateArtists(track: track, forceReset: trackChanged || themeChanged)

        // Album
        updateAlbum(track: track, forceReset: trackChanged || themeChanged)

        // Duration
        durationLabel.stringValue = track.formattedDuration
        durationLabel.textColor = palette.fg40

        // Cover
        loadCoverIfNeeded(uri: track.effectiveCoverUri)

        // Offline & AI badges
        let offlineChanged = updateOfflineBadge(phase: offlinePhase, force: themeChanged)
        let aiChanged = updateAIBadge(isShowing: isShowingAIBadges, status: aiStatus, force: themeChanged)

        // Heart
        updateHeartState()

        // Card background + cover hover/playing overlay + equalizer
        updateVisualStates()

        if layoutChanged || trackChanged || chartModeChanged || offlineChanged || aiChanged || bounds.width > 0 {
            needsLayout = true
            layoutSubtreeIfNeeded()
        }
    }

    // MARK: - Targeted O(1) State Updates

    public func updatePlaybackState(isCurrentTrack: Bool, isPlaying: Bool) {
        let nextPlaying = isCurrentTrack && isPlaying
        guard self.isCurrentTrack != isCurrentTrack || self.isPlaying != nextPlaying else { return }
        self.isCurrentTrack = isCurrentTrack
        self.isPlaying = nextPlaying

        titleLabel.font = .systemFont(ofSize: 13, weight: isCurrentTrack ? .bold : .medium)
        titleLabel.textColor = isCurrentTrack ? palette.accent : palette.fg
        updateLeadingState()
        updateVisualStates()
        needsLayout = true
        layoutSubtreeIfNeeded()
    }

    public func updateLikeState(isLiked: Bool) {
        guard self.isLiked != isLiked else { return }
        self.isLiked = isLiked
        updateHeartState()
    }

    public func updateOfflinePhase(_ phase: TrackOfflinePhase) {
        guard self.offlinePhase != phase else { return }
        self.offlinePhase = phase
        if updateOfflineBadge(phase: phase, force: false) {
            needsLayout = true
            layoutSubtreeIfNeeded()
        }
    }

    public func updateAIStatus(isShowing: Bool, status: YMAIGenerationStatus) {
        guard self.isShowingAIBadges != isShowing || self.aiStatus != status else { return }
        self.isShowingAIBadges = isShowing
        self.aiStatus = status
        if updateAIBadge(isShowing: isShowing, status: status, force: false) {
            needsLayout = true
            layoutSubtreeIfNeeded()
        }
    }

    public func updateSelectionState(isSelected: Bool, isSelectionMode: Bool) {
        guard self.isSelected != isSelected || self.isSelectionMode != isSelectionMode else { return }
        self.isSelected = isSelected
        self.isSelectionMode = isSelectionMode
        updateLeadingState()
        updateVisualStates()
    }

    public func updateHoverTarget(_ target: NativeTrackHoverTarget) {
        guard self.hoverTarget != target else { return }
        let oldTarget = self.hoverTarget
        self.hoverTarget = target

        let oldRowActive = (oldTarget != .none)
        let newRowActive = (target != .none)
        if oldRowActive != newRowActive || oldTarget == .cover || target == .cover {
            updateVisualStates()
        }
        if oldTarget == .heart || target == .heart {
            updateHeartState()
        }
        if case .artist = oldTarget {
            applyArtistHoverColors()
        } else if case .artist = target {
            applyArtistHoverColors()
        }
        if oldTarget == .album || target == .album {
            applyAlbumHoverColor()
        }
        if oldTarget == .offlineBadge || target == .offlineBadge {
            updateTooltip()
        }
    }

    public func updateHostVisibility(_ visible: Bool) {
        guard isHostVisible != visible else { return }
        isHostVisible = visible
        updateEqualizerAnimation()
    }

    public func updateRowIndex(_ index: Int) {
        guard boundRowIndex != index else { return }
        boundRowIndex = index
        updateLeadingState()
    }

    public func applyTheme(_ palette: NativeTrackRowPalette) {
        guard let track = boundTrack else { return }
        self.palette = palette
        lastAppliedThemeId = palette.id
        lastAppliedHeartState = -1
        lastAppliedCheckboxState = -1
        lastAppliedOfflineKind = -1
        lastAppliedAIKey = ""
        lastAppliedArtistUnderlineIndex = nil
        lastAppliedAlbumUnderline = false

        applyThemeStaticColors()
        updateLeadingState()
        titleLabel.textColor = isCurrentTrack ? palette.accent : palette.fg
        updateArtists(track: track, forceReset: true)
        updateAlbum(track: track, forceReset: true)
        durationLabel.textColor = palette.fg40
        let offlineChanged = updateOfflineBadge(phase: offlinePhase, force: true)
        let aiChanged = updateAIBadge(isShowing: isShowingAIBadges, status: aiStatus, force: true)
        updateHeartState()
        updateVisualStates()
        if offlineChanged || aiChanged {
            needsLayout = true
            layoutSubtreeIfNeeded()
        }
    }

    // MARK: - Hit Testing for Native Table Click & Hover Dispatch

    public func hitTestSubTarget(at pointInCell: CGPoint) -> NativeTrackHoverTarget {
        guard let track = boundTrack, !track.isPlaceholder, !track.isSpacer else {
            return bounds.contains(pointInCell) ? .row : .none
        }

        if coverContainer.frame.contains(pointInCell) {
            return .cover
        }

        if heartHitRect.contains(pointInCell) {
            return .heart
        }

        if !offlineIconView.isHidden && offlineIconView.frame.insetBy(dx: -4, dy: -4).contains(pointInCell) {
            return .offlineBadge
        }
        if !offlineRingContainer.isHidden && offlineRingContainer.frame.insetBy(dx: -4, dy: -4).contains(pointInCell) {
            return .offlineBadge
        }

        if !track.artists.isEmpty {
            for i in 0..<visibleArtistCount {
                if artistHitRects[i].contains(pointInCell) {
                    return .artist(i)
                }
            }
        }

        if showAlbum && !isCompactWidth && track.albums.first != nil && albumHitRect.contains(pointInCell) {
            return .album
        }

        let cardRect = cardLayer.frame
        return cardRect.contains(pointInCell) ? .row : .none
    }

    // MARK: - Internal State Updaters

    private func applyThemeStaticColors() {
        coverPlaceholderIcon.contentTintColor = palette.fg40
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        coverContainer.layer?.backgroundColor = palette.coverPlaceholderFill.cgColor
        coverOverlayView.layer?.backgroundColor = palette.coverOverlayFill.cgColor
        let accentCG = palette.accent.cgColor
        for bar in equalizerBarLayers {
            bar.backgroundColor = accentCG
        }
        offlineRingTrackLayer.strokeColor = palette.surfaceComponentHover.cgColor
        offlineRingLayer.strokeColor = accentCG
        CATransaction.commit()
        for sep in artistSeparators {
            sep.textColor = palette.fg40
        }
    }

    private func updateLeadingState() {
        if isSelectionMode {
            indexLabel.isHidden = true
            chartShiftImageView.isHidden = true
            chartShiftLabel.isHidden = true
            checkboxImageView.isHidden = false
            let stateKey = isSelected ? 2 : 1
            if lastAppliedCheckboxState != stateKey {
                lastAppliedCheckboxState = stateKey
                let symbolName = isSelected ? "checkmark.circle.fill" : "circle"
                checkboxImageView.image = NativeTrackRowSymbols.symbol(name: symbolName, pointSize: 15, weight: .semibold)
                checkboxImageView.contentTintColor = isSelected ? palette.accent : palette.fg40
            }
        } else if let chartBadge {
            checkboxImageView.isHidden = true
            indexLabel.isHidden = false
            indexLabel.alignment = .right
            indexLabel.stringValue = "\(chartBadge.position)"
            if chartBadge.position <= 3 {
                indexLabel.font = .monospacedDigitSystemFont(ofSize: isMiniWidth ? 13 : 14, weight: .bold)
                indexLabel.textColor = palette.accent
            } else {
                indexLabel.font = .monospacedDigitSystemFont(ofSize: isMiniWidth ? 12 : 13, weight: isCurrentTrack ? .bold : .medium)
                indexLabel.textColor = isCurrentTrack ? palette.accent : palette.fg60
            }

            switch chartBadge.progress {
            case "up":
                chartShiftLabel.isHidden = true
                chartShiftImageView.isHidden = false
                chartShiftImageView.image = NativeTrackRowSymbols.symbol(name: "arrowtriangle.up.fill", pointSize: 7, weight: .regular)
                chartShiftImageView.contentTintColor = .systemGreen
            case "down":
                chartShiftLabel.isHidden = true
                chartShiftImageView.isHidden = false
                chartShiftImageView.image = NativeTrackRowSymbols.symbol(name: "arrowtriangle.down.fill", pointSize: 7, weight: .regular)
                chartShiftImageView.contentTintColor = .systemRed
            case "new":
                chartShiftImageView.isHidden = true
                chartShiftLabel.isHidden = false
                chartShiftLabel.stringValue = "★"
                chartShiftLabel.font = .systemFont(ofSize: 8, weight: .bold)
                chartShiftLabel.textColor = .systemOrange
            default:
                chartShiftImageView.isHidden = true
                chartShiftLabel.isHidden = false
                chartShiftLabel.stringValue = "•"
                chartShiftLabel.font = .systemFont(ofSize: 8, weight: .regular)
                chartShiftLabel.textColor = palette.fg40
            }
        } else {
            checkboxImageView.isHidden = true
            chartShiftImageView.isHidden = true
            chartShiftLabel.isHidden = true
            indexLabel.isHidden = false
            indexLabel.alignment = .center
            indexLabel.stringValue = boundRowIndex >= 0 ? "\(boundRowIndex + 1)" : ""
            indexLabel.font = .monospacedDigitSystemFont(ofSize: 12, weight: isCurrentTrack ? .bold : .medium)
            indexLabel.textColor = isCurrentTrack ? palette.accent : palette.fg40
        }
    }

    private func updateVisualStates() {
        let isHovered = (hoverTarget != .none)
        let fill: NSColor
        if isSelected {
            fill = palette.surfaceComponentHover
        } else if isCurrentTrack {
            fill = palette.currentRowFill
        } else if isHovered {
            fill = palette.surfaceComponent
        } else {
            fill = .clear
        }

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        cardLayer.backgroundColor = fill.cgColor
        if isCurrentTrack {
            cardLayer.borderWidth = 1.0
            cardLayer.borderColor = palette.currentRowBorder.cgColor
        } else {
            cardLayer.borderWidth = 0.0
            cardLayer.borderColor = nil
        }

        if isHovered {
            coverOverlayView.isHidden = false
            equalizerHostView.isHidden = true
            coverActionImageView.isHidden = false
            let symbolName = isPlaying ? "pause.fill" : "play.fill"
            let size: CGFloat = isCurrentTrack ? 14 : 13
            let weight: NSFont.Weight = isCurrentTrack ? .bold : .regular
            coverActionImageView.image = NativeTrackRowSymbols.symbol(name: symbolName, pointSize: size, weight: weight)
            coverActionImageView.contentTintColor = isCurrentTrack ? palette.accent : .white
        } else if isCurrentTrack {
            coverOverlayView.isHidden = false
            coverActionImageView.isHidden = true
            equalizerHostView.isHidden = false
        } else {
            coverOverlayView.isHidden = true
            coverActionImageView.isHidden = true
            equalizerHostView.isHidden = true
        }
        CATransaction.commit()

        updateEqualizerAnimation()
        updateTooltip()
    }

    private func updateEqualizerAnimation() {
        let shouldAnimate = isCurrentTrack && isPlaying && hoverTarget == .none && isHostVisible && window != nil
        if shouldAnimate {
            startEqualizerAnimationsIfNeeded()
        } else {
            stopEqualizerAnimations()
        }
    }

    private func startEqualizerAnimationsIfNeeded() {
        guard !isEqualizerAnimating else { return }
        isEqualizerAnimating = true
        let minRatio = Self.eqMinHeight / Self.eqMaxHeight
        for (index, bar) in equalizerBarLayers.enumerated() {
            let spec = Self.eqSpecs[index]
            let anim = CABasicAnimation(keyPath: "transform.scale.y")
            anim.fromValue = max(spec.minScale, minRatio)
            anim.toValue = spec.maxScale
            anim.duration = spec.duration
            anim.autoreverses = true
            anim.repeatCount = .infinity
            anim.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            anim.isRemovedOnCompletion = false
            bar.add(anim, forKey: "eqBounce")
        }
    }

    private func stopEqualizerAnimations() {
        isEqualizerAnimating = false
        let minRatio = Self.eqMinHeight / Self.eqMaxHeight
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for (index, bar) in equalizerBarLayers.enumerated() {
            bar.removeAnimation(forKey: "eqBounce")
            let restScale = max(Self.eqSpecs[index].minScale, minRatio)
            bar.transform = CATransform3DMakeScale(1.0, restScale, 1.0)
        }
        CATransaction.commit()
    }

    private func updateArtists(track: YMTrack, forceReset: Bool) {
        if forceReset {
            lastAppliedArtistUnderlineIndex = nil
        }
        if !track.artists.isEmpty {
            let count = min(Self.maxArtistLinks, track.artists.count)
            visibleArtistCount = count
            for i in 0..<Self.maxArtistLinks {
                if i < count {
                    let label = artistLabels[i]
                    label.isHidden = false
                    if forceReset || label.stringValue != track.artists[i].name {
                        label.stringValue = track.artists[i].name
                        label.textColor = palette.fg60
                    }
                } else {
                    artistLabels[i].isHidden = true
                    artistLabels[i].stringValue = ""
                }
                if i < Self.maxArtistLinks - 1 {
                    artistSeparators[i].isHidden = (i >= count - 1)
                }
            }
            applyArtistHoverColors()
        } else {
            visibleArtistCount = 1
            artistLabels[0].isHidden = false
            artistLabels[0].stringValue = track.artistsString
            artistLabels[0].textColor = palette.fg60
            for i in 1..<Self.maxArtistLinks {
                artistLabels[i].isHidden = true
                artistLabels[i].stringValue = ""
            }
            for sep in artistSeparators {
                sep.isHidden = true
            }
        }
    }

    private func applyArtistHoverColors() {
        guard let track = boundTrack, !track.artists.isEmpty else { return }
        let hoveredIndex: Int?
        if case .artist(let idx) = hoverTarget, idx < visibleArtistCount {
            hoveredIndex = idx
        } else {
            hoveredIndex = nil
        }
        if let oldIdx = lastAppliedArtistUnderlineIndex, oldIdx != hoveredIndex, oldIdx < visibleArtistCount {
            let oldName = track.artists[oldIdx].name
            artistLabels[oldIdx].stringValue = oldName
            artistLabels[oldIdx].textColor = palette.fg60
        }
        if let hoveredIndex {
            let name = track.artists[hoveredIndex].name
            artistLabels[hoveredIndex].attributedStringValue = NSAttributedString(
                string: name,
                attributes: [
                    .font: NSFont.systemFont(ofSize: 12, weight: .regular),
                    .foregroundColor: palette.fg,
                    .underlineStyle: NSUnderlineStyle.single.rawValue
                ]
            )
        }
        lastAppliedArtistUnderlineIndex = hoveredIndex
    }

    private func updateAlbum(track: YMTrack, forceReset: Bool) {
        if forceReset {
            lastAppliedAlbumUnderline = false
        }
        if let album = track.albums.first, showAlbum && !isCompactWidth {
            albumLabel.isHidden = false
            if forceReset || albumLabel.stringValue != album.title {
                albumLabel.stringValue = album.title
                albumLabel.textColor = palette.fg60
            }
            applyAlbumHoverColor()
        } else {
            albumLabel.isHidden = true
            albumLabel.stringValue = ""
            lastAppliedAlbumUnderline = false
        }
    }

    private func applyAlbumHoverColor() {
        guard let album = boundTrack?.albums.first, !albumLabel.isHidden else { return }
        let hovered = (hoverTarget == .album)
        guard hovered != lastAppliedAlbumUnderline else { return }
        lastAppliedAlbumUnderline = hovered
        if hovered {
            albumLabel.attributedStringValue = NSAttributedString(
                string: album.title,
                attributes: [
                    .font: NSFont.systemFont(ofSize: 12, weight: .regular),
                    .foregroundColor: palette.fg,
                    .underlineStyle: NSUnderlineStyle.single.rawValue
                ]
            )
        } else {
            albumLabel.stringValue = album.title
            albumLabel.textColor = palette.fg60
        }
    }

    private func updateHeartState() {
        let isHeartHovered = (hoverTarget == .heart)
        let stateKey = (isLiked ? 2 : 0) | (isHeartHovered ? 1 : 0)
        guard lastAppliedHeartState != stateKey else { return }
        lastAppliedHeartState = stateKey

        let symbolName = isLiked ? "heart.fill" : "heart"
        let weight: NSFont.Weight = isLiked ? .semibold : .regular
        let pointSize: CGFloat = isHeartHovered ? 14.5 : 13
        heartImageView.image = NativeTrackRowSymbols.symbol(name: symbolName, pointSize: pointSize, weight: weight)
        heartImageView.contentTintColor = isLiked ? palette.heartRed : (isHeartHovered ? palette.fg80 : palette.fg40)
    }

    @discardableResult
    private func updateOfflineBadge(phase: TrackOfflinePhase, force: Bool) -> Bool {
        let kind: Int
        switch phase {
        case .notDownloaded, .failed: kind = 0
        case .downloaded: kind = 1
        case .queued: kind = 2
        case .downloading: kind = 3
        case .encrypting: kind = 4
        }

        let kindChanged = force || (kind != lastAppliedOfflineKind)
        lastAppliedOfflineKind = kind

        if kindChanged {
            offlineIconView.isHidden = true
            offlineRingContainer.isHidden = true
            encryptingSpinner?.stopAnimation(nil)
            encryptingSpinner?.isHidden = true
        }

        switch phase {
        case .downloaded:
            offlineIconView.isHidden = false
            if kindChanged {
                offlineIconView.image = NativeTrackRowSymbols.symbol(name: "arrow.down.circle.fill", pointSize: 11, weight: .regular)
                offlineIconView.contentTintColor = palette.accent.withAlphaComponent(0.85)
            }
        case .queued:
            offlineIconView.isHidden = false
            if kindChanged {
                offlineIconView.image = NativeTrackRowSymbols.symbol(name: "clock.fill", pointSize: 11, weight: .regular)
                offlineIconView.contentTintColor = palette.fg40
            }
        case .downloading(let progress):
            offlineRingContainer.isHidden = false
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            offlineRingLayer.strokeEnd = max(0.06, min(1.0, progress))
            CATransaction.commit()
        case .encrypting:
            let spinner = encryptingSpinner ?? {
                let s = NSProgressIndicator()
                s.style = .spinning
                s.controlSize = .mini
                s.isDisplayedWhenStopped = false
                addSubview(s)
                encryptingSpinner = s
                return s
            }()
            spinner.isHidden = false
            spinner.startAnimation(nil)
        case .notDownloaded, .failed:
            break
        }

        updateTooltip()
        return kindChanged
    }

    @discardableResult
    private func updateAIBadge(isShowing: Bool, status: YMAIGenerationStatus, force: Bool) -> Bool {
        let shouldShow = isShowing && status.isAIGenerated
        let key = shouldShow ? "\(status.badgeText(compact: true))_\(status.detailText ?? "")_\(palette.id)" : ""
        let changed = force || key != lastAppliedAIKey
        lastAppliedAIKey = key

        if !shouldShow {
            aiBadgeView.isHidden = true
            aiBadgeView.toolTip = nil
            return changed
        }

        aiBadgeView.isHidden = false
        aiBadgeView.toolTip = status.tooltipText ?? "Использование ИИ"
        if changed {
            let colors = palette.aiBadgeColors(for: status)
            aiBadgeLabel.stringValue = status.badgeText(compact: true)
            aiBadgeLabel.textColor = colors.foreground
            aiBadgeIconView.contentTintColor = colors.foreground
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            aiBadgeView.layer?.backgroundColor = colors.background.cgColor
            aiBadgeView.layer?.borderColor = colors.border.cgColor
            CATransaction.commit()
        }
        return changed
    }

    private func updateTooltip() {
        switch hoverTarget {
        case .cover:
            toolTip = isPlaying ? "Пауза" : "Воспроизвести трек"
        case .heart:
            toolTip = isLiked ? "Удалить из Мне нравится" : "Мне нравится"
        case .offlineBadge:
            switch offlinePhase {
            case .queued:
                toolTip = "В очереди на скачивание — нажмите для отмены"
            case .downloading(let progress):
                toolTip = "Скачивание \(Int(progress * 100))% — нажмите для отмены"
            case .encrypting:
                toolTip = "Шифрование оффлайн-трека..."
            case .downloaded:
                toolTip = "Доступно оффлайн"
            case .notDownloaded, .failed:
                toolTip = nil
            }
        default:
            toolTip = nil
        }
    }

    // MARK: - Cover Loading (RAM-first, zero animation, generation-guarded)

    private func loadCoverIfNeeded(uri: String?) {
        if currentCoverUri == uri && hasAppliedCoverForUri {
            return
        }
        coverTask?.cancel()
        coverTask = nil
        coverGeneration &+= 1
        currentCoverUri = uri
        hasAppliedCoverForUri = false

        guard let uri, !uri.isEmpty else {
            applyCoverImage(nil)
            hasAppliedCoverForUri = true
            return
        }

        // Synchronous RAM-cache hit puts artwork on screen in frame 0.
        if let cached = ImagePipeline.shared.cachedImage(for: uri, size: .small) {
            applyCoverImage(cached)
            hasAppliedCoverForUri = true
            return
        }

        applyCoverImage(nil)
        let gen = coverGeneration
        coverTask = Task { @MainActor [weak self] in
            let image = await ImagePipeline.shared.image(for: uri, size: .small)
            guard let self, !Task.isCancelled, self.coverGeneration == gen else { return }
            self.coverTask = nil
            self.applyCoverImage(image)
            self.hasAppliedCoverForUri = true
        }
    }

    private func applyCoverImage(_ image: NSImage?) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if let image, let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil) {
            coverImageLayer.contents = cgImage
            coverPlaceholderIcon.isHidden = true
        } else {
            coverImageLayer.contents = nil
            coverPlaceholderIcon.isHidden = false
        }
        CATransaction.commit()
    }

    // MARK: - Text Measurement (Full Cell Bounds, Never Stripped intrinsicContentSize)

    /// `NSTextField.intrinsicContentSize.width` strips `alignmentRectInsets` (`2pt` left + `2pt` right),
    /// causing single-line labels with `.byTruncatingTail` to clip ~4pt early.
    static func measureTextSize(_ label: NSTextField) -> CGSize {
        if let cell = label.cell {
            let size = cell.cellSize(forBounds: CGRect(x: 0, y: 0, width: 10_000, height: 1_000))
            return CGSize(width: ceil(size.width), height: ceil(size.height))
        }
        let size = label.sizeThatFits(NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude))
        return CGSize(width: ceil(size.width), height: ceil(size.height))
    }

    // MARK: - Manual Frame Layout (Zero AutoLayout)

    public override func layout() {
        super.layout()
        let w = bounds.width
        let h = bounds.height
        guard w > 0, h > 0 else { return }

        let insetY = NativeTrackRowMetrics.verticalInset
        let cardH = min(NativeTrackRowMetrics.cardHeight, max(0, h - insetY * 2))
        let cardW = max(0, w - horizontalPadding * 2)

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        cardLayer.frame = CGRect(x: horizontalPadding, y: insetY, width: cardW, height: cardH)
        CATransaction.commit()

        let innerPad = NativeTrackRowMetrics.innerHorizontalPadding(isMiniWidth: isMiniWidth)
        let spacing = NativeTrackRowMetrics.columnSpacing(isMiniWidth: isMiniWidth)
        let isChartStyle = (chartBadge != nil)
        let indexW = NativeTrackRowMetrics.indexColumnWidth(isMiniWidth: isMiniWidth, isChartStyle: isChartStyle)
        let coverSz = NativeTrackRowMetrics.coverSize
        let heartW = NativeTrackRowMetrics.heartColumnWidth(isMiniWidth: isMiniWidth)
        let durationW = NativeTrackRowMetrics.durationColumnWidth(isMiniWidth: isMiniWidth)
        let showAlbumCol = showAlbum && !isCompactWidth
        let albumW: CGFloat = showAlbumCol ? NativeTrackRowMetrics.albumColumnWidth : 0

        let contentLeft = horizontalPadding + innerPad
        let contentRight = w - horizontalPadding - innerPad
        let midY = insetY + cardH * 0.5

        // Index / Chart Rank + Shift / Checkbox
        let idxSize = Self.measureTextSize(indexLabel)
        let idxH = idxSize.height
        if isChartStyle {
            let shiftW: CGFloat = isMiniWidth ? 12 : 14
            let gap: CGFloat = 2
            let rankW = max(0, indexW - shiftW - gap)
            indexLabel.frame = CGRect(x: contentLeft, y: floor(midY - idxH * 0.5), width: rankW, height: idxH)
            let shiftX = contentLeft + rankW + gap
            chartShiftImageView.frame = CGRect(x: shiftX + floor((shiftW - 9) * 0.5), y: floor(midY - 4.5), width: 9, height: 9)
            let shiftLblH = Self.measureTextSize(chartShiftLabel).height
            chartShiftLabel.frame = CGRect(x: shiftX, y: floor(midY - shiftLblH * 0.5), width: shiftW, height: shiftLblH)
        } else {
            indexLabel.frame = CGRect(x: contentLeft, y: floor(midY - idxH * 0.5), width: indexW, height: idxH)
        }
        checkboxImageView.frame = CGRect(x: contentLeft + floor((indexW - 18) * 0.5), y: floor(midY - 9), width: 18, height: 18)

        // Cover
        let coverX = contentLeft + indexW + spacing
        let coverY = floor(midY - coverSz * 0.5)
        coverContainer.frame = CGRect(x: coverX, y: coverY, width: coverSz, height: coverSz)
        coverImageView.frame = CGRect(x: 0, y: 0, width: coverSz, height: coverSz)
        coverOverlayView.frame = CGRect(x: 0, y: 0, width: coverSz, height: coverSz)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        coverImageLayer.frame = CGRect(x: 0, y: 0, width: coverSz, height: coverSz)
        CATransaction.commit()
        let eqW = Self.eqBarWidth * 4 + Self.eqBarSpacing * 3
        equalizerHostView.frame = CGRect(
            x: floor((coverSz - eqW) * 0.5),
            y: floor((coverSz - Self.eqMaxHeight) * 0.5),
            width: eqW,
            height: Self.eqMaxHeight
        )
        coverActionImageView.frame = CGRect(x: floor((coverSz - 18) * 0.5), y: floor((coverSz - 18) * 0.5), width: 18, height: 18)
        coverPlaceholderIcon.frame = CGRect(x: 0, y: 0, width: coverSz, height: coverSz)

        // Right-aligned columns: Duration <- Heart <- Album
        let durX = contentRight - durationW
        let durH = Self.measureTextSize(durationLabel).height
        durationLabel.frame = CGRect(x: durX, y: floor(midY - durH * 0.5), width: durationW, height: durH)

        let heartX = durX - spacing - heartW
        heartHitRect = CGRect(x: heartX, y: floor(midY - 14), width: heartW, height: 28)
        let heartIconSz: CGFloat = 20
        heartImageView.frame = CGRect(
            x: heartX + floor((heartW - heartIconSz) * 0.5),
            y: floor(midY - heartIconSz * 0.5),
            width: heartIconSz,
            height: heartIconSz
        )

        var textMaxX = heartX - spacing
        if showAlbumCol {
            let albumX = heartX - spacing - albumW
            let albSize = Self.measureTextSize(albumLabel)
            let albH = albSize.height
            albumLabel.frame = CGRect(x: albumX, y: floor(midY - albH * 0.5), width: albumW, height: albH)
            albumHitRect = CGRect(x: albumX, y: floor(midY - albH * 0.5) - 2, width: min(albumW, albSize.width), height: albH + 4)
            textMaxX = albumX - 4
        } else {
            albumHitRect = .zero
        }

        // Middle column: Title + badges & Artists
        let textX = coverX + coverSz + spacing
        let textAvailableW = max(0, textMaxX - textX)

        // Vertical centering for 2 lines (title ~16pt + gap 2pt + artist ~15pt = ~33pt)
        let titleSize = Self.measureTextSize(titleLabel)
        let titleH = titleSize.height
        let artistH = Self.measureTextSize(artistLabels[0]).height
        let blockH = titleH + 2 + artistH
        let blockTop = floor(midY - blockH * 0.5)

        // Measure inline badges from right edge of title line
        var badgesWidth: CGFloat = 0
        let hasOfflineBadge = !offlineIconView.isHidden || !offlineRingContainer.isHidden || !(encryptingSpinner?.isHidden ?? true)
        let offlineSize: CGFloat = 14
        if hasOfflineBadge {
            badgesWidth += 6 + offlineSize
        }

        var aiBadgeW: CGFloat = 0
        let aiBadgeH: CGFloat = 15
        var aiLabelSize: CGSize = .zero
        if !aiBadgeView.isHidden {
            aiLabelSize = Self.measureTextSize(aiBadgeLabel)
            aiBadgeW = 5 + 10 + 3 + aiLabelSize.width + 5
            badgesWidth += 6 + aiBadgeW
        }

        let naturalTitleW = titleSize.width
        let maxTitleW = max(0, textAvailableW - badgesWidth)
        let actualTitleW = min(naturalTitleW, maxTitleW)
        titleLabel.frame = CGRect(x: textX, y: blockTop, width: actualTitleW, height: titleH)

        var badgeCursorX = textX + actualTitleW + 6
        if hasOfflineBadge {
            let badgeY = floor(blockTop + (titleH - offlineSize) * 0.5)
            if !offlineIconView.isHidden {
                offlineIconView.frame = CGRect(x: badgeCursorX, y: badgeY, width: offlineSize, height: offlineSize)
            } else if !offlineRingContainer.isHidden {
                offlineRingContainer.frame = CGRect(x: badgeCursorX + 1, y: badgeY + 1, width: 12, height: 12)
            } else if let spinner = encryptingSpinner, !spinner.isHidden {
                spinner.frame = CGRect(x: badgeCursorX, y: badgeY, width: offlineSize, height: offlineSize)
            }
            badgeCursorX += offlineSize + 6
        }

        if !aiBadgeView.isHidden {
            let badgeY = floor(blockTop + (titleH - aiBadgeH) * 0.5)
            aiBadgeView.frame = CGRect(x: badgeCursorX, y: badgeY, width: aiBadgeW, height: aiBadgeH)
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            aiBadgeView.layer?.cornerRadius = aiBadgeH * 0.5
            CATransaction.commit()
            aiBadgeIconView.frame = CGRect(x: 5, y: floor((aiBadgeH - 10) * 0.5), width: 10, height: 10)
            let lblH = aiLabelSize.height
            aiBadgeLabel.frame = CGRect(x: 18, y: floor((aiBadgeH - lblH) * 0.5), width: max(0, aiBadgeW - 23), height: lblH)
        }

        // Artist links row
        let artistY = blockTop + titleH + 2
        var artistX = textX
        let artistEndX = textX + textAvailableW
        for i in 0..<Self.maxArtistLinks {
            artistHitRects[i] = .zero
            guard i < visibleArtistCount else { continue }
            let remaining = max(0, artistEndX - artistX)
            if remaining <= 4 {
                artistLabels[i].frame = .zero
                if i > 0 { artistSeparators[i - 1].frame = .zero }
                continue
            }
            let lbl = artistLabels[i]
            let naturalW = Self.measureTextSize(lbl).width
            let wToUse = min(naturalW, remaining)
            lbl.frame = CGRect(x: artistX, y: artistY, width: wToUse, height: artistH)
            artistHitRects[i] = CGRect(x: artistX, y: artistY - 1, width: wToUse, height: artistH + 2)
            artistX += wToUse

            if i < visibleArtistCount - 1 {
                let sep = artistSeparators[i]
                let sepSize = Self.measureTextSize(sep)
                // Adjacent NSTextFields each include ~2pt internal horizontal padding, so 0pt frame gap renders ~4pt visually.
                if artistX + sepSize.width + 12 <= artistEndX {
                    sep.frame = CGRect(x: artistX, y: floor(artistY + (artistH - sepSize.height) * 0.5), width: sepSize.width, height: sepSize.height)
                    artistX += sepSize.width
                } else {
                    sep.frame = .zero
                    artistX = artistEndX
                }
            }
        }
    }
}

// MARK: - Lightweight Skeleton Placeholder Cell

@MainActor
public final class NativeTrackPlaceholderCellView: NSTableCellView {
    public static let reuseIdentifier = NSUserInterfaceItemIdentifier("NativeTrackPlaceholderCellView")

    private let indexLabel = NSTextField(labelWithString: "")
    private let coverSkeleton = CALayer()
    private let titleSkeleton = CALayer()
    private let artistSkeleton = CALayer()

    private var horizontalPadding: CGFloat = NativeTrackRowMetrics.defaultHorizontalPadding
    private var isMiniWidth: Bool = false

    public override var isFlipped: Bool { true }

    public override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        let nullActions: [String: CAAction] = ["bounds": NSNull(), "position": NSNull(), "frame": NSNull(), "backgroundColor": NSNull()]
        layer?.actions = nullActions

        indexLabel.alignment = .center
        indexLabel.font = .monospacedDigitSystemFont(ofSize: 12, weight: .medium)
        indexLabel.maximumNumberOfLines = 1
        indexLabel.isSelectable = false
        indexLabel.isEditable = false
        addSubview(indexLabel)

        coverSkeleton.cornerRadius = 6
        coverSkeleton.cornerCurve = .continuous
        coverSkeleton.actions = nullActions
        layer?.addSublayer(coverSkeleton)

        titleSkeleton.cornerRadius = 4
        titleSkeleton.cornerCurve = .continuous
        titleSkeleton.actions = nullActions
        layer?.addSublayer(titleSkeleton)

        artistSkeleton.cornerRadius = 3
        artistSkeleton.cornerCurve = .continuous
        artistSkeleton.actions = nullActions
        layer?.addSublayer(artistSkeleton)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    public func configure(
        rowIndex: Int,
        palette: NativeTrackRowPalette,
        horizontalPadding: CGFloat,
        isMiniWidth: Bool
    ) {
        self.horizontalPadding = horizontalPadding
        self.isMiniWidth = isMiniWidth
        indexLabel.stringValue = "\(rowIndex + 1)"
        indexLabel.textColor = palette.fg40.withAlphaComponent(0.5)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        coverSkeleton.backgroundColor = palette.skeletonFill.cgColor
        titleSkeleton.backgroundColor = palette.skeletonFill.cgColor
        artistSkeleton.backgroundColor = palette.skeletonSubFill.cgColor
        CATransaction.commit()
        needsLayout = true
        layoutSubtreeIfNeeded()
    }

    public override func layout() {
        super.layout()
        let w = bounds.width
        let h = bounds.height
        guard w > 0, h > 0 else { return }

        let innerPad = NativeTrackRowMetrics.innerHorizontalPadding(isMiniWidth: isMiniWidth)
        let spacing = NativeTrackRowMetrics.columnSpacing(isMiniWidth: isMiniWidth)
        let indexW = NativeTrackRowMetrics.indexColumnWidth(isMiniWidth: isMiniWidth)
        let coverSz = NativeTrackRowMetrics.coverSize
        let midY = h * 0.5
        let contentLeft = horizontalPadding + innerPad

        let idxH = NativeTrackRowCellView.measureTextSize(indexLabel).height
        indexLabel.frame = CGRect(x: contentLeft, y: floor(midY - idxH * 0.5), width: indexW, height: idxH)

        let coverX = contentLeft + indexW + spacing
        let textX = coverX + coverSz + spacing

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        coverSkeleton.frame = CGRect(x: coverX, y: floor(midY - coverSz * 0.5), width: coverSz, height: coverSz)
        titleSkeleton.frame = CGRect(x: textX, y: floor(midY - 13), width: 120, height: 12)
        artistSkeleton.frame = CGRect(x: textX, y: floor(midY + 3), width: 80, height: 10)
        CATransaction.commit()
    }
}
