import SwiftUI
import AppKit

/// Scroll axis locked for a horizontal carousel gesture so vertical trackpad/wheel
/// scrolling passes smoothly through to the enclosing vertical `NSScrollView`.
public enum YMCarouselScrollAxis: Equatable, Sendable {
    case horizontal
    case vertical

    public static func resolve(dx: CGFloat, dy: CGFloat, canScrollHorizontally: Bool) -> YMCarouselScrollAxis {
        guard canScrollHorizontally else { return .vertical }
        return abs(dx) > abs(dy) ? .horizontal : .vertical
    }
}

/// Pure AppKit horizontal scroll container for card carousels inside `NativeTrackTableView`.
/// Replaces SwiftUI `ScrollView(.horizontal)` inside `NSHostingView` headers/footers because
/// `SwiftUI.HostingScrollView` swallows vertical `scrollWheel` events on macOS 14/15.
public struct YMHorizontalCarousel<Content: View>: NSViewRepresentable {
    public let resetKey: AnyHashable?
    public let content: Content

    public init(
        resetKey: AnyHashable? = nil,
        @ViewBuilder content: () -> Content
    ) {
        self.resetKey = resetKey
        self.content = content()
    }

    public func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    public func makeNSView(context: Context) -> YMHorizontalCarouselScrollView {
        let scrollView = YMHorizontalCarouselScrollView()
        let docView = YMCarouselDocumentView()
        let wrapped = YMCarouselFixedSizeContent(content: content)
        let hosting = NSHostingView(rootView: wrapped)
        hosting.sizingOptions = [.intrinsicContentSize]
        hosting.translatesAutoresizingMaskIntoConstraints = true
        hosting.wantsLayer = true
        hosting.layoutSubtreeIfNeeded()

        let size = Self.measureContentSize(hosting)
        hosting.frame = CGRect(origin: .zero, size: size)
        docView.addSubview(hosting)
        docView.frame = CGRect(origin: .zero, size: size)
        scrollView.documentView = docView
        scrollView.syncElasticityAndClamp()

        context.coordinator.hostingView = hosting
        context.coordinator.docView = docView
        context.coordinator.lastResetKey = resetKey
        return scrollView
    }

    public func updateNSView(_ nsView: YMHorizontalCarouselScrollView, context: Context) {
        guard let hosting = context.coordinator.hostingView,
              let docView = context.coordinator.docView else { return }

        hosting.rootView = YMCarouselFixedSizeContent(content: content)
        hosting.layoutSubtreeIfNeeded()
        let size = Self.measureContentSize(hosting)
        if abs(docView.frame.width - size.width) > 0.5 || abs(docView.frame.height - size.height) > 0.5 {
            hosting.frame = CGRect(origin: .zero, size: size)
            docView.frame = CGRect(origin: .zero, size: size)
        }

        if let resetKey, context.coordinator.lastResetKey != resetKey {
            context.coordinator.lastResetKey = resetKey
            nsView.scrollToLeading()
        } else {
            nsView.syncElasticityAndClamp()
        }
    }

    public func sizeThatFits(
        _ proposal: ProposedViewSize,
        nsView: YMHorizontalCarouselScrollView,
        context: Context
    ) -> CGSize? {
        let height = max(0, ceil(context.coordinator.docView?.frame.height ?? 0))
        let width: CGFloat
        if let proposedW = proposal.width, proposedW.isFinite {
            width = max(0, proposedW)
        } else {
            width = max(0, ceil(context.coordinator.docView?.frame.width ?? 0))
        }
        return CGSize(width: width, height: height)
    }

    private static func measureContentSize<V: View>(_ hosting: NSHostingView<V>) -> CGSize {
        let fit = hosting.fittingSize
        return CGSize(width: max(0, ceil(fit.width)), height: max(0, ceil(fit.height)))
    }

    @MainActor
    public final class Coordinator {
        var hostingView: NSHostingView<YMCarouselFixedSizeContent<Content>>?
        var docView: YMCarouselDocumentView?
        var lastResetKey: AnyHashable?
    }
}

struct YMCarouselFixedSizeContent<Content: View>: View {
    let content: Content

    var body: some View {
        content.fixedSize(horizontal: true, vertical: true)
    }
}

@MainActor
public final class YMCarouselDocumentView: NSView {
    public override var isFlipped: Bool { true }
}

@MainActor
public final class YMHorizontalCarouselScrollView: NSScrollView {
    private var activeGestureAxis: YMCarouselScrollAxis? = nil
    private var activeMomentumAxis: YMCarouselScrollAxis? = nil
    private var pendingBeginEvent: NSEvent? = nil

    public override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        hasHorizontalScroller = false
        hasVerticalScroller = false
        borderType = .noBorder
        drawsBackground = false
        automaticallyAdjustsContentInsets = false
        verticalScrollElasticity = .none
        horizontalScrollElasticity = .allowed
        usesPredominantAxisScrolling = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    public var canScrollHorizontally: Bool {
        guard let doc = documentView else { return false }
        return doc.bounds.width > contentView.bounds.width + 0.5
    }

    public override func layout() {
        super.layout()
        syncElasticityAndClamp()
    }

    public func scrollToLeading() {
        contentView.scroll(to: .zero)
        reflectScrolledClipView(contentView)
        syncElasticityAndClamp()
    }

    public func syncElasticityAndClamp() {
        let canScroll = canScrollHorizontally
        let desiredElasticity: NSScrollView.Elasticity = canScroll ? .allowed : .none
        if horizontalScrollElasticity != desiredElasticity {
            horizontalScrollElasticity = desiredElasticity
        }
        guard let doc = documentView else { return }
        let maxX = max(0, doc.bounds.width - contentView.bounds.width)
        if contentView.bounds.origin.x > maxX {
            contentView.scroll(to: CGPoint(x: maxX, y: 0))
            reflectScrolledClipView(contentView)
        }
    }

    private func resolveOuterScrollView() -> NSScrollView? {
        var ancestor = superview
        while let view = ancestor {
            if let sv = view as? NSScrollView, sv !== self {
                return sv
            }
            ancestor = view.superview
        }
        return nil
    }

    private func decideAxis(for event: NSEvent) -> YMCarouselScrollAxis {
        let dx = event.hasPreciseScrollingDeltas ? event.scrollingDeltaX : event.deltaX
        let dy = event.hasPreciseScrollingDeltas ? event.scrollingDeltaY : event.deltaY
        return YMCarouselScrollAxis.resolve(dx: dx, dy: dy, canScrollHorizontally: canScrollHorizontally)
    }

    private func dispatch(_ event: NSEvent, along axis: YMCarouselScrollAxis) {
        if axis == .vertical {
            if let outer = resolveOuterScrollView() {
                outer.scrollWheel(with: event)
            } else {
                nextResponder?.scrollWheel(with: event)
            }
        } else {
            super.scrollWheel(with: event)
        }
    }

    public override func scrollWheel(with event: NSEvent) {
        let isMomentum = !event.momentumPhase.isEmpty
        let isGestureEvent = !event.phase.isEmpty

        if isMomentum {
            if event.momentumPhase == .began && activeMomentumAxis == nil {
                activeMomentumAxis = decideAxis(for: event)
            }
            let axis = activeMomentumAxis ?? decideAxis(for: event)
            if event.momentumPhase == .ended || event.momentumPhase == .cancelled {
                activeMomentumAxis = nil
            }
            dispatch(event, along: axis)
            return
        }

        if isGestureEvent {
            if event.phase == .began || event.phase == .mayBegin {
                activeGestureAxis = nil
                activeMomentumAxis = nil
                pendingBeginEvent = nil

                let dx = event.hasPreciseScrollingDeltas ? event.scrollingDeltaX : event.deltaX
                let dy = event.hasPreciseScrollingDeltas ? event.scrollingDeltaY : event.deltaY
                if !canScrollHorizontally {
                    activeGestureAxis = .vertical
                } else if abs(dx) > 0.01 || abs(dy) > 0.01 {
                    activeGestureAxis = decideAxis(for: event)
                } else {
                    // Defer `.began` until the first non-zero delta determines the dominant axis.
                    pendingBeginEvent = event
                    return
                }
            }

            if activeGestureAxis == nil {
                let dx = event.hasPreciseScrollingDeltas ? event.scrollingDeltaX : event.deltaX
                let dy = event.hasPreciseScrollingDeltas ? event.scrollingDeltaY : event.deltaY
                if abs(dx) > 0.01 || abs(dy) > 0.01 {
                    let axis = decideAxis(for: event)
                    activeGestureAxis = axis
                    if let begin = pendingBeginEvent {
                        pendingBeginEvent = nil
                        dispatch(begin, along: axis)
                    }
                } else if event.phase == .ended || event.phase == .cancelled {
                    pendingBeginEvent = nil
                    return
                } else {
                    return
                }
            }

            let axis = activeGestureAxis ?? .vertical
            if event.phase == .ended || event.phase == .cancelled {
                activeMomentumAxis = axis
                activeGestureAxis = nil
                pendingBeginEvent = nil
            }
            dispatch(event, along: axis)
            return
        }

        // Discrete mouse wheel events (no trackpad phase / momentumPhase)
        let axis = decideAxis(for: event)
        dispatch(event, along: axis)
    }
}
