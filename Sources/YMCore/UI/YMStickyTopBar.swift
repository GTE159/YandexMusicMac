import SwiftUI
import AppKit

// MARK: - Native macOS Window Drag Handle

/// AppKit drag surface that initiates native macOS window dragging on mouse down
/// and standard macOS titlebar zoom on double click.
/// Placed in `.background(...)` behind interactive controls so buttons remain 100% clickable.
public struct YMWindowDragHandle: NSViewRepresentable {
    public var allowsDoubleClickZoom: Bool
    public init(allowsDoubleClickZoom: Bool = true) {
        self.allowsDoubleClickZoom = allowsDoubleClickZoom
    }
    public func makeNSView(context: Context) -> YMWindowDragNSView {
        let view = YMWindowDragNSView()
        view.allowsDoubleClickZoom = allowsDoubleClickZoom
        return view
    }
    public func updateNSView(_ nsView: YMWindowDragNSView, context: Context) {
        nsView.allowsDoubleClickZoom = allowsDoubleClickZoom
    }
}

public final class YMWindowDragNSView: NSView {
    public var allowsDoubleClickZoom: Bool = true
    public override var mouseDownCanMoveWindow: Bool { false }
    public override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    public override func mouseDown(with event: NSEvent) {
        guard let window, !window.styleMask.contains(.fullScreen) else { return }
        if event.clickCount == 2 {
            guard allowsDoubleClickZoom else { return }
            switch UserDefaults.standard.string(forKey: "AppleActionOnDoubleClick") {
            case "None":
                return
            case "Minimize":
                window.performMiniaturize(nil)
            default:
                window.performZoom(nil)
            }
        } else {
            window.performDrag(with: event)
        }
    }
}

public extension View {
    func ymCleanListStyle(minRowHeight: CGFloat = 36) -> some View {
        self
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
            .environment(\.defaultMinListRowHeight, minRowHeight)
    }

    func ymCleanListRow(insets: EdgeInsets = EdgeInsets()) -> some View {
        self
            .listRowInsets(insets)
            .listRowSeparator(.hidden)
            .listRowBackground(Color.clear)
    }

    @ViewBuilder
    func ymTrackScrollOffset(threshold: CGFloat, isScrolled: Binding<Bool>) -> some View {
        self.background(
            YMAppKitScrollOffsetObserver(threshold: threshold, isScrolled: isScrolled)
                .allowsHitTesting(false)
        )
    }
}

// MARK: - Zero-Overhead AppKit Scroll Threshold Sentinel

/// Zero-height AppKit sentinel placed inside a `ScrollView` or `List`.
/// Observes `NSClipView.boundsDidChangeNotification` directly (without `GeometryReader`,
/// `onScrollGeometryChange`, or `onScrollPhaseChange`) and updates `isScrolled` ONLY when
/// crossing `threshold ± 6`.
public struct YMScrollTopSentinel: View {
    let coordinateSpaceName: String
    let threshold: CGFloat
    @Binding var isScrolled: Bool

    public init(
        coordinateSpaceName: String,
        threshold: CGFloat = 60,
        isScrolled: Binding<Bool>
    ) {
        self.coordinateSpaceName = coordinateSpaceName
        self.threshold = threshold
        self._isScrolled = isScrolled
    }

    public var body: some View {
        Color.clear.frame(height: 0)
    }
}

private struct YMAppKitScrollOffsetObserver: NSViewRepresentable {
    let threshold: CGFloat
    @Binding var isScrolled: Bool

    func makeNSView(context: Context) -> YMScrollOffsetObserverNSView {
        let view = YMScrollOffsetObserverNSView()
        view.threshold = threshold
        view.lastIsScrolled = isScrolled
        view.onScrolledChange = { next in
            if self.isScrolled != next {
                self.isScrolled = next
            }
        }
        return view
    }

    func updateNSView(_ nsView: YMScrollOffsetObserverNSView, context: Context) {
        nsView.threshold = threshold
        nsView.onScrolledChange = { next in
            if self.isScrolled != next {
                self.isScrolled = next
            }
        }
        nsView.syncInitialScrolledIfUnattached(isScrolled)
        nsView.attachIfNeeded()
    }

    static func dismantleNSView(_ nsView: YMScrollOffsetObserverNSView, coordinator: ()) {
        nsView.detach()
    }
}

@MainActor
func ymFindSiblingClipView(from view: NSView) -> NSClipView? {
    if let sv = view.enclosingScrollView {
        return sv.contentView
    }
    guard let window = view.window else { return nil }
    let selfInWindow = view.convert(view.bounds, to: nil)
    // Wait until layout assigns non-empty bounds so we never latch onto an unrelated sibling NSScrollView
    guard !selfInWindow.isEmpty else { return nil }

    var bestScrollView: NSScrollView?
    var bestArea: CGFloat = 0

    var ancestor: NSView? = view.superview
    var depth = 0
    while let current = ancestor, depth < 6 {
        // Never escape out into the parent NSSplitView (which also contains the sidebar column)
        if current is NSSplitView { break }
        depth += 1
        var stack: [NSView] = current.subviews
        while let candidate = stack.popLast() {
            if let sv = candidate as? NSScrollView {
                // Skip hidden, off-window, or dying (documentView == nil) scroll views from outgoing tabs
                guard sv.window === window,
                      !sv.isHiddenOrHasHiddenAncestor,
                      let docView = sv.documentView,
                      docView.window === window else { continue }
                let svInWindow = sv.convert(sv.bounds, to: nil)
                let overlap = svInWindow.intersection(selfInWindow)
                if !overlap.isNull && !overlap.isEmpty {
                    let area = overlap.width * overlap.height
                    if area > bestArea {
                        bestArea = area
                        bestScrollView = sv
                    }
                }
            } else if !(candidate is NSSplitView) {
                stack.append(contentsOf: candidate.subviews)
            }
        }
        if bestScrollView != nil { break }
        if current === window.contentView { break }
        ancestor = current.superview
    }
    return bestScrollView?.contentView
}

@MainActor
private final class YMScrollOffsetObserverNSView: NSView {
    var threshold: CGFloat = 60
    var lastIsScrolled: Bool = false
    var onScrolledChange: ((Bool) -> Void)?

    private weak var observedClipView: NSClipView?
    private var boundsObserver: (any NSObjectProtocol)?
    private var hasScheduledDeferredAttach = false
    private var hasScheduledReverify = false
    private var attachmentGeneration: UInt64 = 0

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil {
            detach()
        } else {
            attachIfNeeded()
        }
    }

    override func viewDidMoveToSuperview() {
        super.viewDidMoveToSuperview()
        attachIfNeeded()
    }

    override func layout() {
        super.layout()
        if let obs = observedClipView {
            if obs.window !== window || obs.documentView == nil || obs.isHiddenOrHasHiddenAncestor {
                detach()
                attachIfNeeded()
            }
        } else {
            attachIfNeeded()
        }
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        nil
    }

    func syncInitialScrolledIfUnattached(_ value: Bool) {
        if observedClipView == nil {
            lastIsScrolled = value
        }
    }

    private func resolveTargetClipView() -> NSClipView? {
        ymFindSiblingClipView(from: self)
    }

    func attachIfNeeded() {
        guard let clipView = resolveTargetClipView() else {
            if window != nil && !hasScheduledDeferredAttach {
                hasScheduledDeferredAttach = true
                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    self.hasScheduledDeferredAttach = false
                    self.attachIfNeeded()
                }
            }
            return
        }
        guard observedClipView !== clipView else { return }
        detach()
        observedClipView = clipView
        clipView.postsBoundsChangedNotifications = true
        let gen = attachmentGeneration
        boundsObserver = NotificationCenter.default.addObserver(
            forName: NSView.boundsDidChangeNotification,
            object: clipView,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.evaluateOffset()
            }
        }
        evaluateOffset(deferStateUpdate: true)
        schedulePostAttachReverify(generation: gen)
    }

    private func schedulePostAttachReverify(generation: UInt64) {
        guard !hasScheduledReverify else { return }
        hasScheduledReverify = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.hasScheduledReverify = false
            guard self.window != nil, self.attachmentGeneration == generation else { return }
            if let obs = self.observedClipView,
               (obs.window !== self.window || obs.documentView == nil || obs.isHiddenOrHasHiddenAncestor) {
                self.detach()
                self.attachIfNeeded()
            } else if let fresh = self.resolveTargetClipView(), fresh !== self.observedClipView {
                self.attachIfNeeded()
            }
        }
    }

    func detach() {
        attachmentGeneration &+= 1
        if let obs = boundsObserver {
            NotificationCenter.default.removeObserver(obs)
            boundsObserver = nil
        }
        observedClipView = nil
    }

    private func evaluateOffset(deferStateUpdate: Bool = false) {
        guard let clipView = observedClipView,
              let window,
              clipView.window === window,
              clipView.documentView != nil else { return }
        let y: CGFloat
        if clipView.isFlipped {
            y = clipView.bounds.origin.y + clipView.contentInsets.top
        } else {
            let docHeight = clipView.documentView?.bounds.height ?? 0
            y = docHeight - clipView.bounds.maxY + clipView.contentInsets.top
        }
        let hysteresis: CGFloat = 6
        let next = lastIsScrolled
            ? (y > threshold - hysteresis)
            : (y > threshold + hysteresis)
        if next != lastIsScrolled {
            lastIsScrolled = next
            if deferStateUpdate {
                let gen = attachmentGeneration
                DispatchQueue.main.async { [weak self] in
                    guard let self,
                          self.attachmentGeneration == gen,
                          self.observedClipView != nil,
                          self.lastIsScrolled == next else { return }
                    self.onScrolledChange?(next)
                }
            } else {
                onScrolledChange?(next)
            }
        }
    }
}

// MARK: - Compact Sticky Top Bar (For Main Sections)

/// Sleek, compact macOS floating top bar (`42 pt`) that appears smoothly with frosted glass
/// when the user scrolls down past a screen's hero header, and provides a native draggable
/// titlebar area to easily move the app window around the desktop.
///
/// Uses a persistent pure-AppKit surface (`YMStickyTopBarSurfaceView`) animated via a single
/// `NSAnimationContext` `alphaValue` fade to eliminate the macOS 15 SwiftUI transition flicker
/// caused by tearing down `NSVisualEffectView` alongside `.transition(.opacity)`.
public struct YMStickyTopBar: View {
    public let title: String
    public var showLiveDot: Bool = false
    public let isVisible: Bool

    @UIState private var windowState = WindowState.shared
    @UIState private var themeManager = YMThemeManager.shared

    public init(title: String, showLiveDot: Bool = false, isVisible: Bool) {
        self.title = title
        self.showLiveDot = showLiveDot
        self.isVisible = isVisible
    }

    public var body: some View {
        let dragHeight: CGFloat = isVisible ? 42 : (windowState.needsTopChromeClearance ? 44 : 24)
        let palette = themeManager.resolvedPalette

        ZStack(alignment: .topLeading) {
            // 1. Native persistent frosted glass + title surface (non-hit-testing)
            YMStickyTopBarSurface(
                title: title,
                showLiveDot: showLiveDot,
                isVisible: isVisible,
                leadingInset: windowState.topToolbarLeadingInset,
                palette: palette
            )
            .frame(height: 50)
            .frame(maxWidth: .infinity)
            .ignoresSafeArea(.container, edges: .top)
            .allowsHitTesting(false)

            // 2. Window Drag Handle on top of background
            YMWindowDragHandle()
                .frame(maxWidth: .infinity)
                .frame(height: dragHeight)
        }
        .frame(maxWidth: .infinity, alignment: .top)
    }
}

private struct YMStickyTopBarSurface: NSViewRepresentable {
    let title: String
    let showLiveDot: Bool
    let isVisible: Bool
    let leadingInset: CGFloat
    let palette: YMThemePalette
    var barHeight: CGFloat = 42

    func makeNSView(context: Context) -> YMStickyTopBarSurfaceView {
        let view = YMStickyTopBarSurfaceView()
        view.apply(
            title: title,
            showLiveDot: showLiveDot,
            isVisible: isVisible,
            leadingInset: leadingInset,
            palette: palette,
            barHeight: barHeight,
            animated: false
        )
        return view
    }

    func updateNSView(_ nsView: YMStickyTopBarSurfaceView, context: Context) {
        nsView.apply(
            title: title,
            showLiveDot: showLiveDot,
            isVisible: isVisible,
            leadingInset: leadingInset,
            palette: palette,
            barHeight: barHeight,
            animated: true
        )
    }
}

private final class YMFlippedDecorView: NSView {
    override var isFlipped: Bool { true }
}

@MainActor
private final class YMStickyTopBarSurfaceView: NSView {
    private static let shadowHeight: CGFloat = 8
    private static let fadeDuration: TimeInterval = 0.18
    private static let hiddenTitleOffsetY: CGFloat = -6
    private var barHeight: CGFloat = 42

    private let visualEffectView = NSVisualEffectView()
    private let backdropDecorView = YMFlippedDecorView()
    private let tintLayer = CALayer()
    private let borderLayer = CALayer()
    private let shadowGradientLayer = CAGradientLayer()

    private let contentContainer = NSView()
    private let titleLabel = NSTextField(labelWithString: "")
    private let livePillView = NSView()
    private let liveDotLayer = CALayer()
    private let liveTextLabel = NSTextField(labelWithString: "в эфире")

    private var targetVisible: Bool = false
    private var hasConfiguredOnce: Bool = false
    private var animationGeneration: UInt64 = 0
    private var leadingInset: CGFloat = 24
    private var showLiveDot: Bool = false
    private var lastThemeId: String = ""
    private var titleOffsetY: CGFloat = 0

    override var isFlipped: Bool { true }

    private static let nullActions: [String: CAAction] = [
        "bounds": NSNull(),
        "position": NSNull(),
        "frame": NSNull(),
        "backgroundColor": NSNull(),
        "colors": NSNull(),
        "opacity": NSNull()
    ]

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.masksToBounds = false
        layer?.actions = Self.nullActions

        visualEffectView.material = .headerView
        visualEffectView.blendingMode = .withinWindow
        visualEffectView.state = .followsWindowActiveState
        visualEffectView.wantsLayer = true
        visualEffectView.layer?.actions = Self.nullActions
        addSubview(visualEffectView)

        // Explicit subview z-order: visualEffectView -> backdropDecorView -> contentContainer
        // prevents layer-ordering drift between macOS 14/15/27.
        backdropDecorView.wantsLayer = true
        backdropDecorView.layer?.masksToBounds = false
        backdropDecorView.layer?.actions = Self.nullActions
        addSubview(backdropDecorView)

        tintLayer.actions = Self.nullActions
        backdropDecorView.layer?.addSublayer(tintLayer)

        borderLayer.actions = Self.nullActions
        backdropDecorView.layer?.addSublayer(borderLayer)

        shadowGradientLayer.startPoint = CGPoint(x: 0.5, y: 0.0)
        shadowGradientLayer.endPoint = CGPoint(x: 0.5, y: 1.0)
        shadowGradientLayer.actions = Self.nullActions
        backdropDecorView.layer?.addSublayer(shadowGradientLayer)

        contentContainer.wantsLayer = true
        contentContainer.layer?.actions = Self.nullActions
        addSubview(contentContainer)

        titleLabel.font = .systemFont(ofSize: 14, weight: .semibold)
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.maximumNumberOfLines = 1
        titleLabel.usesSingleLineMode = true
        titleLabel.isSelectable = false
        titleLabel.isEditable = false
        contentContainer.addSubview(titleLabel)

        livePillView.wantsLayer = true
        livePillView.layer?.actions = Self.nullActions
        livePillView.isHidden = true
        liveDotLayer.actions = Self.nullActions
        livePillView.layer?.addSublayer(liveDotLayer)
        liveTextLabel.font = .systemFont(ofSize: 10.5, weight: .bold)
        liveTextLabel.maximumNumberOfLines = 1
        liveTextLabel.usesSingleLineMode = true
        liveTextLabel.isSelectable = false
        liveTextLabel.isEditable = false
        livePillView.addSubview(liveTextLabel)
        contentContainer.addSubview(livePillView)

        alphaValue = 0
        isHidden = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        nil
    }

    func apply(
        title: String,
        showLiveDot: Bool,
        isVisible: Bool,
        leadingInset: CGFloat,
        palette: YMThemePalette,
        barHeight: CGFloat = 42,
        animated: Bool
    ) {
        let contentChanged = titleLabel.stringValue != title
            || self.showLiveDot != showLiveDot
            || abs(self.leadingInset - leadingInset) > 0.5
            || abs(self.barHeight - barHeight) > 0.5

        if titleLabel.stringValue != title {
            titleLabel.stringValue = title
        }
        self.showLiveDot = showLiveDot
        self.leadingInset = leadingInset
        self.barHeight = barHeight
        livePillView.isHidden = !showLiveDot

        if lastThemeId != palette.id {
            lastThemeId = palette.id
            applyPalette(palette)
        }

        if contentChanged {
            needsLayout = true
            layoutSubtreeIfNeeded()
        }

        let visibilityChanged = !hasConfiguredOnce || (targetVisible != isVisible)
        hasConfiguredOnce = true
        targetVisible = isVisible

        guard visibilityChanged else { return }

        animationGeneration &+= 1
        let gen = animationGeneration

        if !animated {
            isHidden = !isVisible
            alphaValue = isVisible ? 1.0 : 0.0
            titleOffsetY = isVisible ? 0.0 : Self.hiddenTitleOffsetY
            updateContentContainerFrame()
            return
        }

        if isVisible {
            if isHidden {
                alphaValue = 0.0
                titleOffsetY = Self.hiddenTitleOffsetY
                updateContentContainerFrame()
                isHidden = false
            }
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = Self.fadeDuration
                ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
                ctx.allowsImplicitAnimation = true
                self.animator().alphaValue = 1.0
                self.contentContainer.animator().frame.origin = CGPoint(x: 0, y: 0)
            } completionHandler: {
                MainActor.assumeIsolated {
                    guard self.animationGeneration == gen else { return }
                    self.titleOffsetY = 0.0
                }
            }
        } else {
            guard !isHidden else { return }
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = Self.fadeDuration
                ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
                ctx.allowsImplicitAnimation = true
                self.animator().alphaValue = 0.0
                self.contentContainer.animator().frame.origin = CGPoint(x: 0, y: Self.hiddenTitleOffsetY)
            } completionHandler: {
                MainActor.assumeIsolated {
                    guard self.animationGeneration == gen, !self.targetVisible else { return }
                    self.titleOffsetY = Self.hiddenTitleOffsetY
                    self.isHidden = true
                }
            }
        }
    }

    private func applyPalette(_ palette: YMThemePalette) {
        visualEffectView.appearance = NSAppearance(named: palette.isLight ? .aqua : .darkAqua)
        let bgColor = NSColor(palette.bg)
        let fgColor = NSColor(palette.fg)
        let borderColor = NSColor(palette.border)
        let accentColor = NSColor(palette.accent)
        let shadowColor = NSColor(palette.shadowColor)

        titleLabel.textColor = fgColor
        liveTextLabel.textColor = accentColor

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        tintLayer.backgroundColor = bgColor.withAlphaComponent(palette.isLight ? 0.78 : 0.74).cgColor
        borderLayer.backgroundColor = borderColor.cgColor
        shadowGradientLayer.colors = [
            shadowColor.withAlphaComponent(0.28).cgColor,
            shadowColor.withAlphaComponent(0.0).cgColor
        ]
        liveDotLayer.backgroundColor = accentColor.cgColor
        livePillView.layer?.backgroundColor = accentColor.withAlphaComponent(0.14).cgColor
        CATransaction.commit()
    }

    private func updateContentContainerFrame() {
        contentContainer.frame = CGRect(x: 0, y: titleOffsetY, width: bounds.width, height: barHeight)
    }

    override func layout() {
        super.layout()
        let w = bounds.width
        guard w > 0 else { return }

        visualEffectView.frame = CGRect(x: 0, y: 0, width: w, height: barHeight)
        backdropDecorView.frame = CGRect(x: 0, y: 0, width: w, height: barHeight + Self.shadowHeight)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        tintLayer.frame = CGRect(x: 0, y: 0, width: w, height: barHeight)
        borderLayer.frame = CGRect(x: 0, y: barHeight - 1, width: w, height: 1)
        shadowGradientLayer.frame = CGRect(x: 0, y: barHeight, width: w, height: Self.shadowHeight)
        CATransaction.commit()

        updateContentContainerFrame()

        let rightInset: CGFloat = 24
        let maxContentW = max(0, w - leadingInset - rightInset)

        var pillW: CGFloat = 0
        let pillH: CGFloat = 18
        if showLiveDot {
            let liveLabelSize = liveTextLabel.cell?.cellSize(forBounds: CGRect(x: 0, y: 0, width: 200, height: 40)) ?? .zero
            let lw = ceil(liveLabelSize.width)
            let lh = ceil(liveLabelSize.height)
            pillW = 7 + 6 + 4 + lw + 7
            liveTextLabel.frame = CGRect(x: 17, y: floor((pillH - lh) * 0.5), width: lw, height: lh)
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            livePillView.layer?.cornerRadius = pillH * 0.5
            liveDotLayer.frame = CGRect(x: 7, y: floor((pillH - 6) * 0.5), width: 6, height: 6)
            liveDotLayer.cornerRadius = 3
            CATransaction.commit()
        }

        let titleSize = titleLabel.cell?.cellSize(forBounds: CGRect(x: 0, y: 0, width: 10_000, height: 100)) ?? .zero
        let titleH = ceil(titleSize.height)
        let titleReserve = showLiveDot ? (pillW + 8) : 0
        let titleW = min(ceil(titleSize.width), max(0, maxContentW - titleReserve))
        titleLabel.frame = CGRect(
            x: leadingInset,
            y: floor((barHeight - titleH) * 0.5),
            width: titleW,
            height: titleH
        )

        if showLiveDot {
            livePillView.frame = CGRect(
                x: leadingInset + titleW + 8,
                y: floor((barHeight - pillH) * 0.5),
                width: pillW,
                height: pillH
            )
        }
    }
}

// MARK: - Sticky Detail Top Bar (With Pinned Back Button & Animated Title)

/// Compact pinned navigation header for detail views (Album, Artist, Playlist Detail).
/// Keeps the "Назад" button always accessible and the entire bar draggable,
/// while fading in the frosted glass backdrop and compact title smoothly on scroll.
public struct YMStickyDetailTopBar: View {
    public let backTitle: String
    public let title: String
    public let isScrolled: Bool
    public let onBack: () -> Void

    @UIState private var windowState = WindowState.shared
    @UIState private var themeManager = YMThemeManager.shared

    public init(
        backTitle: String = "Назад",
        title: String,
        isScrolled: Bool,
        onBack: @escaping () -> Void
    ) {
        self.backTitle = backTitle
        self.title = title
        self.isScrolled = isScrolled
        self.onBack = onBack
    }

    public var body: some View {
        let palette = themeManager.resolvedPalette

        HStack(spacing: 12) {
            Button(action: onBack) {
                HStack(spacing: 4) {
                    Image(systemName: "chevron.left")
                        .font(.system(size: 12, weight: .semibold))
                    Text(backTitle)
                        .font(.system(size: 12.5, weight: .medium))
                }
                .foregroundStyle(YMTheme.fg)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(Capsule().fill(YMTheme.surfaceComponent))
                .overlay(Capsule().strokeBorder(YMTheme.border, lineWidth: 1))
            }
            .buttonStyle(.plain)
            .keyboardShortcut("[", modifiers: .command)

            Text(title)
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(YMTheme.fg)
                .lineLimit(1)
                .allowsHitTesting(false)
                .opacity(isScrolled ? 1 : 0)
                .offset(y: isScrolled ? 0 : 4)
                .animation(.easeOut(duration: 0.18), value: isScrolled)

            Spacer(minLength: 8)
        }
        .padding(.leading, windowState.topToolbarLeadingInset)
        .padding(.trailing, 24)
        .frame(height: 44)
        .frame(maxWidth: .infinity)
        .background(alignment: .top) {
            ZStack(alignment: .top) {
                // Persistent pure-AppKit backdrop avoids macOS 15 SwiftUI `VisualEffectBlur` teardown stutters.
                YMStickyTopBarSurface(
                    title: "",
                    showLiveDot: false,
                    isVisible: isScrolled,
                    leadingInset: 0,
                    palette: palette,
                    barHeight: 44
                )
                .frame(height: 52)
                .frame(maxWidth: .infinity)
                .ignoresSafeArea(.container, edges: .top)
                .allowsHitTesting(false)

                YMWindowDragHandle()
                    .frame(height: 44)
                    .ignoresSafeArea(.container, edges: .top)
            }
        }
    }
}
