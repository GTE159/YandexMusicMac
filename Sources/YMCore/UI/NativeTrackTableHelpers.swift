import SwiftUI
import AppKit

// MARK: - Layout Metrics (Shared Single Source of Truth)

public enum NativeTrackRowMetrics: Sendable {
    public static let cardHeight: CGFloat = 50
    public static let verticalInset: CGFloat = 1
    public static let totalRowHeight: CGFloat = cardHeight + verticalInset * 2 // 52 pt
    public static let spacerRowHeight: CGFloat = 16
    public static let coverSize: CGFloat = 40
    public static let coverCornerRadius: CGFloat = 6
    public static let cardCornerRadius: CGFloat = 10
    public static let albumColumnWidth: CGFloat = 180
    public static let defaultHorizontalPadding: CGFloat = 14
    public static let playerBarHeight: CGFloat = 76
    public static let abovePlayerLyricsHeight: CGFloat = 74

    public static func innerHorizontalPadding(isMiniWidth: Bool) -> CGFloat {
        isMiniWidth ? 6 : 10
    }

    public static func columnSpacing(isMiniWidth: Bool) -> CGFloat {
        isMiniWidth ? 8 : 12
    }

    public static func indexColumnWidth(isMiniWidth: Bool, isChartStyle: Bool = false) -> CGFloat {
        if isChartStyle {
            return isMiniWidth ? 46 : 50
        }
        return isMiniWidth ? 42 : 44
    }

    public static func heartColumnWidth(isMiniWidth: Bool) -> CGFloat {
        isMiniWidth ? 28 : 32
    }

    public static func durationColumnWidth(isMiniWidth: Bool) -> CGFloat {
        isMiniWidth ? 44 : 52
    }

    public static func titleMinWidth(isMiniWidth: Bool) -> CGFloat {
        isMiniWidth ? 100 : 180
    }

    public static func bottomInset(isAbovePlayerLyricsVisible: Bool) -> CGFloat {
        playerBarHeight + (isAbovePlayerLyricsVisible ? abovePlayerLyricsHeight : 0)
    }
}

// MARK: - Chart Rank Badge

public struct NativeTrackChartBadge: Sendable, Equatable {
    public let position: Int
    public let progress: String?

    public init(position: Int, progress: String?) {
        self.position = position
        self.progress = progress
    }
}

// MARK: - Hover Sub-Region

public enum NativeTrackHoverTarget: Equatable, Sendable {
    case none
    case row
    case cover
    case artist(Int)
    case album
    case heart
    case offlineBadge
}

// MARK: - Resolved AppKit Theme Palette

/// Pre-resolved `NSColor` / `CGColor` tokens derived once per theme change so AppKit cells
/// never invoke SwiftUI `Color` bridging while scrolling.
public struct NativeTrackRowPalette: Sendable {
    public let id: String
    public let isLight: Bool
    public let bg: NSColor
    public let surface: NSColor
    public let surfaceComponent: NSColor
    public let surfaceComponentHover: NSColor
    public let border: NSColor
    public let fg: NSColor
    public let fg80: NSColor
    public let fg60: NSColor
    public let fg40: NSColor
    public let accent: NSColor
    public let heartRed: NSColor
    public let currentRowFill: NSColor
    public let currentRowBorder: NSColor
    public let coverPlaceholderFill: NSColor
    public let coverOverlayFill: NSColor
    public let skeletonFill: NSColor
    public let skeletonSubFill: NSColor

    public init(from palette: YMThemePalette) {
        let appearanceName: NSAppearance.Name = palette.isLight ? .aqua : .darkAqua
        let appearance = NSAppearance(named: appearanceName)

        func resolve(_ color: Color) -> NSColor {
            var resolved = NSColor.labelColor
            let draw = {
                let ns = NSColor(color)
                resolved = ns.usingColorSpace(.sRGB) ?? ns
            }
            if let appearance {
                appearance.performAsCurrentDrawingAppearance(draw)
            } else {
                draw()
            }
            return resolved
        }

        let resolvedAccent = resolve(palette.accent)
        let resolvedSurfaceComponent = resolve(palette.surfaceComponent)

        self.id = "\(palette.id)_\(palette.isLight ? "L" : "D")"
        self.isLight = palette.isLight
        self.bg = resolve(palette.bg)
        self.surface = resolve(palette.surface)
        self.surfaceComponent = resolvedSurfaceComponent
        self.surfaceComponentHover = resolve(palette.surfaceComponentHover)
        self.border = resolve(palette.border)
        self.fg = resolve(palette.fg)
        self.fg80 = resolve(palette.fg80)
        self.fg60 = resolve(palette.fg60)
        self.fg40 = resolve(palette.fg40)
        self.accent = resolvedAccent
        self.heartRed = NSColor(srgbRed: 238 / 255, green: 68 / 255, blue: 78 / 255, alpha: 1.0)
        self.currentRowFill = resolvedAccent.withAlphaComponent(palette.isLight ? 0.12 : 0.09)
        self.currentRowBorder = resolvedAccent.withAlphaComponent(0.24)
        self.coverPlaceholderFill = NSColor.secondaryLabelColor.withAlphaComponent(0.15)
        self.coverOverlayFill = NSColor.black.withAlphaComponent(0.55)
        self.skeletonFill = resolvedSurfaceComponent
        self.skeletonSubFill = resolvedSurfaceComponent.withAlphaComponent(resolvedSurfaceComponent.alphaComponent * 0.6)
    }

    public func aiBadgeColors(for status: YMAIGenerationStatus) -> (foreground: NSColor, background: NSColor, border: NSColor) {
        switch status {
        case .full:
            let fg = isLight
                ? NSColor(srgbRed: 0.45, green: 0.22, blue: 0.80, alpha: 1.0)
                : NSColor(srgbRed: 0.80, green: 0.67, blue: 1.00, alpha: 1.0)
            return (fg, fg.withAlphaComponent(isLight ? 0.14 : 0.18), fg.withAlphaComponent(0.42))
        case .partial, .labeled:
            let fg = isLight
                ? NSColor(srgbRed: 0.36, green: 0.30, blue: 0.78, alpha: 1.0)
                : NSColor(srgbRed: 0.70, green: 0.68, blue: 1.00, alpha: 1.0)
            return (fg, fg.withAlphaComponent(isLight ? 0.12 : 0.16), fg.withAlphaComponent(0.36))
        case .possible:
            let fg = isLight
                ? NSColor(srgbRed: 0.62, green: 0.36, blue: 0.08, alpha: 1.0)
                : NSColor(srgbRed: 0.96, green: 0.76, blue: 0.44, alpha: 1.0)
            return (fg, fg.withAlphaComponent(isLight ? 0.13 : 0.16), fg.withAlphaComponent(0.36))
        case .unknown, .unlabeled:
            return (.clear, .clear, .clear)
        }
    }
}

// MARK: - Cached SF Symbols

@MainActor
public enum NativeTrackRowSymbols {
    private static var cache: [String: NSImage] = [:]

    public static func symbol(
        name: String,
        pointSize: CGFloat,
        weight: NSFont.Weight
    ) -> NSImage? {
        let key = "\(name)_\(pointSize)_\(weight.rawValue)"
        if let existing = cache[key] {
            return existing
        }
        let config = NSImage.SymbolConfiguration(pointSize: pointSize, weight: weight)
        guard let image = NSImage(systemSymbolName: name, accessibilityDescription: nil)?
            .withSymbolConfiguration(config) else {
            return nil
        }
        image.isTemplate = true
        cache[key] = image
        return image
    }
}

// MARK: - Row Diffing Engine

public struct NativeTrackRowSnapshot: Equatable, Sendable {
    public let id: String
    public let isPlaceholder: Bool
    public let isSpacer: Bool
    public let displayTitle: String
    public let artistsSignature: String
    public let albumTitle: String?
    public let coverUri: String?
    public let durationMs: Int?
    public let available: Bool?

    public init(track: YMTrack) {
        self.id = track.id
        self.isPlaceholder = track.isPlaceholder
        self.isSpacer = track.isSpacer
        self.displayTitle = track.displayTitle
        if track.artists.isEmpty {
            self.artistsSignature = track.artistsString
        } else {
            self.artistsSignature = track.artists.prefix(4).map { "\($0.id):\($0.name)" }.joined(separator: "|")
        }
        self.albumTitle = track.albums.first?.title
        self.coverUri = track.effectiveCoverUri
        self.durationMs = track.durationMs
        self.available = track.available
    }
}

public enum NativeTrackListDiffPlan: Equatable, Sendable {
    case none
    case updateIndices(IndexSet)
    case append(startIndex: Int, updatedIndices: IndexSet)
    case incremental(removals: IndexSet, insertions: IndexSet, updatedIndices: IndexSet)
    case fullReload
}

public enum NativeTrackListDiff {
    public static func compute(
        old oldTracks: [YMTrack],
        new newTracks: [YMTrack],
        maxIncrementalChanges: Int = 50
    ) -> NativeTrackListDiffPlan {
        // Fast pointer equality check avoids O(N) scan when SwiftUI re-renders unrelated state.
        let sameStorage: Bool = oldTracks.withUnsafeBufferPointer { oldBuf in
            newTracks.withUnsafeBufferPointer { newBuf in
                oldBuf.count == newBuf.count && oldBuf.baseAddress == newBuf.baseAddress
            }
        }
        if sameStorage {
            return .none
        }

        if oldTracks.isEmpty && newTracks.isEmpty {
            return .none
        }

        if oldTracks.isEmpty || newTracks.isEmpty {
            return .fullReload
        }

        // Case 1: Identical count and identical IDs in place (common during lazy placeholder hydration).
        if oldTracks.count == newTracks.count {
            var idsMatch = true
            for i in 0..<oldTracks.count {
                if oldTracks[i].id != newTracks[i].id {
                    idsMatch = false
                    break
                }
            }
            if idsMatch {
                var changed = IndexSet()
                for i in 0..<oldTracks.count {
                    if NativeTrackRowSnapshot(track: oldTracks[i]) != NativeTrackRowSnapshot(track: newTracks[i]) {
                        changed.insert(i)
                    }
                }
                return changed.isEmpty ? .none : .updateIndices(changed)
            }
        }

        // Case 2: Pure append (common during pagination with loadMoreLikedTracks / artist tracks).
        if newTracks.count > oldTracks.count {
            var prefixIdsMatch = true
            for i in 0..<oldTracks.count {
                if oldTracks[i].id != newTracks[i].id {
                    prefixIdsMatch = false
                    break
                }
            }
            if prefixIdsMatch {
                var changed = IndexSet()
                for i in 0..<oldTracks.count {
                    if NativeTrackRowSnapshot(track: oldTracks[i]) != NativeTrackRowSnapshot(track: newTracks[i]) {
                        changed.insert(i)
                    }
                }
                return .append(startIndex: oldTracks.count, updatedIndices: changed)
            }
        }

        // Case 3: Modest unique-ID insertions/removals (like / unlike / single track deletion).
        let oldIds = oldTracks.map(\.id)
        let newIds = newTracks.map(\.id)
        guard Set(oldIds).count == oldIds.count, Set(newIds).count == newIds.count else {
            return .fullReload
        }

        let diff = newIds.difference(from: oldIds)
        guard !diff.isEmpty else {
            return .fullReload
        }
        if diff.removals.count + diff.insertions.count > maxIncrementalChanges {
            return .fullReload
        }

        var removals = IndexSet()
        var insertions = IndexSet()
        for change in diff {
            switch change {
            case .remove(let offset, _, _):
                removals.insert(offset)
            case .insert(let offset, _, _):
                insertions.insert(offset)
            }
        }

        // Identify surviving items whose metadata changed so we can refresh them in place.
        let oldById = Dictionary(uniqueKeysWithValues: oldTracks.map { ($0.id, $0) })
        var updated = IndexSet()
        for (newIndex, track) in newTracks.enumerated() where !insertions.contains(newIndex) {
            if let oldTrack = oldById[track.id],
               NativeTrackRowSnapshot(track: oldTrack) != NativeTrackRowSnapshot(track: track) {
                updated.insert(newIndex)
            }
        }

        return .incremental(removals: removals, insertions: insertions, updatedIndices: updated)
    }
}

// MARK: - Selection & Double-Click State Machine

public struct NativeTrackClickResult: Equatable, Sendable {
    public let selectedIds: Set<String>
    public let shouldPlayTrack: Bool
}

public struct NativeTrackSelectionLogic: Sendable {
    public var selectionAnchorId: String? = nil
    public var lastClickedTrackId: String? = nil
    public var lastClickTimestamp: TimeInterval = 0

    public init() {}

    public mutating func handleRowClick(
        tracks: [YMTrack],
        index: Int,
        currentSelectedIds: Set<String>,
        isSelectionMode: Bool,
        isCommandPressed: Bool,
        isShiftPressed: Bool,
        clickCount: Int,
        timestamp: TimeInterval,
        doubleClickInterval: TimeInterval
    ) -> NativeTrackClickResult {
        guard tracks.indices.contains(index) else {
            return NativeTrackClickResult(selectedIds: currentSelectedIds, shouldPlayTrack: false)
        }
        let track = tracks[index]
        guard !track.isSpacer else {
            return NativeTrackClickResult(selectedIds: currentSelectedIds, shouldPlayTrack: false)
        }

        if isShiftPressed {
            let anchorIdx = selectionAnchorId.flatMap { anchorId in
                tracks.firstIndex(where: { $0.id == anchorId })
            } ?? index
            let low = min(anchorIdx, index)
            let high = max(anchorIdx, index)
            var updated = currentSelectedIds
            for i in low...high {
                let candidate = tracks[i]
                if !candidate.isSpacer {
                    updated.insert(candidate.id)
                }
            }
            lastClickedTrackId = track.id
            lastClickTimestamp = timestamp
            return NativeTrackClickResult(selectedIds: updated, shouldPlayTrack: false)
        }

        if isCommandPressed || isSelectionMode {
            var updated = currentSelectedIds
            if updated.contains(track.id) {
                updated.remove(track.id)
            } else {
                updated.insert(track.id)
            }
            selectionAnchorId = track.id
            lastClickedTrackId = track.id
            lastClickTimestamp = timestamp
            return NativeTrackClickResult(selectedIds: updated, shouldPlayTrack: false)
        }

        let isDouble = clickCount >= 2
            || (currentSelectedIds == [track.id]
                && lastClickedTrackId == track.id
                && (timestamp - lastClickTimestamp) <= doubleClickInterval)
        selectionAnchorId = track.id
        lastClickedTrackId = track.id
        lastClickTimestamp = timestamp
        return NativeTrackClickResult(selectedIds: [track.id], shouldPlayTrack: isDouble)
    }
}

// MARK: - Closure NSMenuItem

@MainActor
final class NativeClosureMenuItem: NSMenuItem {
    private let actionHandler: @MainActor () -> Void

    init(
        title: String,
        symbolName: String? = nil,
        isEnabled: Bool = true,
        isDestructive: Bool = false,
        handler: @escaping @MainActor () -> Void
    ) {
        self.actionHandler = handler
        super.init(title: title, action: #selector(handleAction), keyEquivalent: "")
        self.target = self
        self.isEnabled = isEnabled
        if let symbolName,
           let img = NativeTrackRowSymbols.symbol(name: symbolName, pointSize: 12, weight: .regular) {
            self.image = img
        }
        if isDestructive {
            self.attributedTitle = NSAttributedString(
                string: title,
                attributes: [
                    .foregroundColor: NSColor.systemRed,
                    .font: NSFont.menuFont(ofSize: 0)
                ]
            )
        }
    }

    @available(*, unavailable)
    required init(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    @objc private func handleAction() {
        actionHandler()
    }
}
