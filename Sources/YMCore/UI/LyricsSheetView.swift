import SwiftUI
import AppKit
import CoreImage

// MARK: - Fullscreen Synced Lyrics View (Apple Music Style)

/// Fullscreen "Now Playing" synchronized lyrics experience inspired by Apple Music.
/// Features an opaque pre-blurred atmospheric cover backdrop, adaptive two-column layout,
/// isolated 120 FPS karaoke list with Equatable rows, manual scroll auto-pause,
/// and instant mode switching to the compact above-player lyrics bar.
public struct LyricsSheetView: View {
    @UIState private var coordinator = NavigationCoordinator.shared
    @UIState private var audioEngine = AudioPlayerEngine.shared
    @UIState private var themeManager = YMThemeManager.shared
    @UIState private var windowState = WindowState.shared

    @UIState private var syncedLyrics: YMSyncedLyrics? = nil
    @UIState private var supplement: YMTrackSupplement? = nil
    @UIState private var isLoading = true
    @UIState private var errorMessage: String? = nil

    @UIState private var blurredBackdropImage: NSImage? = nil
    @UIState private var blurredBackdropUri: String? = nil

    private let networkClient = YMNetworkClient.shared
    private let explicitTrack: YMTrack?

    public init(track: YMTrack? = nil) {
        self.explicitTrack = track
    }

    private var currentTrack: YMTrack? {
        explicitTrack ?? coordinator.lyricsTrack ?? audioEngine.currentTrack
    }

    private var isShowingPlayingTrack: Bool {
        guard let shown = currentTrack, let playing = audioEngine.currentTrack else { return false }
        return shown.id == playing.id
    }

    private var headerContextTitle: String {
        if audioEngine.isWaveMode {
            let waveTitle = audioEngine.activeWaveContext.title.trimmingCharacters(in: .whitespacesAndNewlines)
            if !waveTitle.isEmpty {
                return waveTitle
            }
        }
        return "Сейчас играет"
    }

    public var body: some View {
        ZStack {
            atmosphericBackdrop

            VStack(spacing: 0) {
                headerBar

                GeometryReader { geo in
                    if geo.size.width >= 720 {
                        wideLayout(width: geo.size.width)
                    } else {
                        compactLayout
                    }
                }
            }
            .padding(.bottom, 76)
        }
        .task(id: currentTrack?.id) {
            await loadLyricsAsync()
        }
        .task(id: currentTrack?.effectiveCoverUri) {
            await loadBackdropImageAsync()
        }
        .onDisappear {
            if !coordinator.isLyricsPresented {
                coordinator.lyricsTrack = nil
            }
        }
    }

    // MARK: - Atmospheric Backdrop (Pre-Blurred Once Per Track)

    @ViewBuilder
    private var atmosphericBackdrop: some View {
        let isLight = YMTheme.isLight
        let baseColor = YMTheme.bg

        ZStack {
            // Opaque base prevents the underlying track list from bleeding through
            baseColor

            if let image = blurredBackdropImage {
                GeometryReader { geo in
                    Image(nsImage: image)
                        .resizable()
                        .interpolation(.medium)
                        .aspectRatio(contentMode: .fill)
                        .frame(width: geo.size.width, height: geo.size.height)
                        .scaleEffect(1.12)
                        .opacity(isLight ? 0.24 : 0.34)
                        .clipped()
                }
                .allowsHitTesting(false)
                .animation(.easeInOut(duration: 0.40), value: blurredBackdropUri)
            }

            // Symmetrical soft contrast gradient preserving high text legibility across bright & dark album art
            LinearGradient(
                stops: isLight
                    ? [
                        .init(color: baseColor.opacity(0.66), location: 0.0),
                        .init(color: baseColor.opacity(0.56), location: 0.5),
                        .init(color: baseColor.opacity(0.66), location: 1.0)
                    ]
                    : [
                        .init(color: Color.black.opacity(0.56), location: 0.0),
                        .init(color: Color.black.opacity(0.46), location: 0.5),
                        .init(color: Color.black.opacity(0.56), location: 1.0)
                    ],
                startPoint: .top,
                endPoint: .bottom
            )
            .allowsHitTesting(false)
        }
        .ignoresSafeArea()
    }

    // MARK: - Top Header Bar

    @ViewBuilder
    private var headerBar: some View {
        HStack(alignment: .center, spacing: 12) {
            HStack(spacing: 8) {
                Image(systemName: audioEngine.isWaveMode ? "waveform.path.ecg" : "music.note")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(YMTheme.accent)

                Text(headerContextTitle)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(YMTheme.fg80)
                    .lineLimit(1)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(
                Capsule(style: .continuous)
                    .fill(YMTheme.surfaceComponent)
                    .overlay(
                        Capsule(style: .continuous)
                            .strokeBorder(YMTheme.border, lineWidth: 1)
                    )
            )
            .allowsHitTesting(false)

            Spacer()

            HStack(spacing: 10) {
                Button {
                    withAnimation(.spring(response: 0.35, dampingFraction: 0.82)) {
                        coordinator.lyricsPosition = .abovePlayer
                    }
                } label: {
                    Image(systemName: "rectangle.bottomthird.inset.filled")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(YMTheme.fg80)
                        .frame(width: 30, height: 30)
                        .background(Circle().fill(YMTheme.surfaceComponent))
                }
                .buttonStyle(.plain)
                .help("Свернуть в компактную полосу над плеером")

                Button {
                    withAnimation(.spring(response: 0.35, dampingFraction: 0.82)) {
                        coordinator.isLyricsPresented = false
                        coordinator.lyricsTrack = nil
                    }
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 12, weight: .bold))
                        .foregroundStyle(YMTheme.fg80)
                        .frame(width: 30, height: 30)
                        .background(Circle().fill(YMTheme.surfaceComponent))
                }
                .buttonStyle(.plain)
                .keyboardShortcut(.escape, modifiers: [])
                .help("Закрыть текст песни (Esc)")
            }
        }
        .padding(.leading, windowState.topToolbarLeadingInset)
        .padding(.trailing, 24)
        .padding(.top, windowState.isFullScreen ? 20 : 10)
        .padding(.bottom, 12)
        .background(YMWindowDragHandle())
    }

    // MARK: - Wide Two-Column Layout (width >= 720)

    @ViewBuilder
    private func wideLayout(width: CGFloat) -> some View {
        let leftColumnWidth = max(280, min(width * 0.40, 420))

        HStack(alignment: .center, spacing: 32) {
            // Left Column (~40%): Artwork, track info, clickable artists & album, like button
            VStack(spacing: 20) {
                Spacer(minLength: 0)

                if let track = currentTrack {
                    CachedCoverImage(
                        coverUri: track.effectiveCoverUri,
                        size: .large,
                        displaySize: 260,
                        cornerRadius: 16
                    )
                    .shadow(
                        color: Color.black.opacity(YMTheme.isLight ? 0.18 : 0.50),
                        radius: 28,
                        x: 0,
                        y: 14
                    )

                    VStack(spacing: 8) {
                        Text(track.displayTitle)
                            .font(.title2.bold())
                            .foregroundStyle(YMTheme.fg)
                            .multilineTextAlignment(.center)
                            .lineLimit(2)
                            .frame(maxWidth: 280)
                            .onAppear {
                                TrackAIMetadataStore.shared.ensureLoaded(trackId: track.id, priority: .high)
                            }
                            .onChange(of: track.id) { _, newId in
                                TrackAIMetadataStore.shared.ensureLoaded(trackId: newId, priority: .high)
                            }

                        YMTrackAIBadge(trackId: track.id, compact: false)

                        if !track.artists.isEmpty {
                            let prefixArtists = Array(track.artists.prefix(4))
                            HStack(spacing: 4) {
                                ForEach(prefixArtists) { artist in
                                    Button {
                                        navigateAndDismiss(to: .artist(id: artist.id, name: artist.name))
                                    } label: {
                                        Text(artist.name)
                                            .font(.system(size: 14, weight: .medium))
                                            .foregroundStyle(YMTheme.fg80)
                                            .lineLimit(1)
                                    }
                                    .buttonStyle(.plain)

                                    if artist.id != prefixArtists.last?.id {
                                        Text("•")
                                            .font(.system(size: 10))
                                            .foregroundStyle(YMTheme.fg40)
                                    }
                                }
                            }
                            .frame(maxWidth: 280)
                            .clipped()
                        } else if !track.artistsString.isEmpty {
                            Text(track.artistsString)
                                .font(.system(size: 14, weight: .medium))
                                .foregroundStyle(YMTheme.fg80)
                                .lineLimit(1)
                                .frame(maxWidth: 280)
                        }

                        if let album = track.albums.first {
                            Button {
                                navigateAndDismiss(to: .album(id: album.id, title: album.title))
                            } label: {
                                Text(album.title)
                                    .font(.system(size: 12, weight: .medium))
                                    .foregroundStyle(YMTheme.fg60)
                                    .lineLimit(1)
                            }
                            .buttonStyle(.plain)
                            .frame(maxWidth: 260)
                        }

                        LyricsLikeButton(track: track, compact: false)
                    }
                } else {
                    VStack(spacing: 12) {
                        Image(systemName: "music.note")
                            .font(.system(size: 44))
                            .foregroundStyle(YMTheme.fg40)
                        Text("Ничего не воспроизводится")
                            .font(.headline)
                            .foregroundStyle(YMTheme.fg60)
                    }
                }

                Spacer(minLength: 0)
            }
            .frame(width: leftColumnWidth)
            .frame(maxHeight: .infinity)

            // Right Column (~60%): Masked scrollable lyrics viewport
            lyricsViewport
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .padding(.horizontal, 32)
        .padding(.bottom, 12)
    }

    // MARK: - Compact Layout (width < 720)

    @ViewBuilder
    private var compactLayout: some View {
        VStack(spacing: 0) {
            if let track = currentTrack {
                HStack(alignment: .center, spacing: 12) {
                    CachedCoverImage(
                        coverUri: track.effectiveCoverUri,
                        size: .small,
                        displaySize: 44,
                        cornerRadius: 8
                    )
                    .shadow(color: YMTheme.shadowColor, radius: 6, x: 0, y: 3)

                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 6) {
                            Text(track.displayTitle)
                                .font(.system(size: 15, weight: .bold))
                                .foregroundStyle(YMTheme.fg)
                                .lineLimit(1)

                            YMTrackAIBadge(trackId: track.id)
                        }
                        .onAppear {
                            TrackAIMetadataStore.shared.ensureLoaded(trackId: track.id, priority: .high)
                        }
                        .onChange(of: track.id) { _, newId in
                            TrackAIMetadataStore.shared.ensureLoaded(trackId: newId, priority: .high)
                        }

                        if !track.artists.isEmpty {
                            let prefixArtists = Array(track.artists.prefix(4))
                            HStack(spacing: 4) {
                                ForEach(prefixArtists) { artist in
                                    Button {
                                        navigateAndDismiss(to: .artist(id: artist.id, name: artist.name))
                                    } label: {
                                        Text(artist.name)
                                            .font(.system(size: 12, weight: .medium))
                                            .foregroundStyle(YMTheme.fg60)
                                            .lineLimit(1)
                                    }
                                    .buttonStyle(.plain)
                                    .help("Перейти к исполнителю: \(artist.name)")

                                    if artist.id != prefixArtists.last?.id {
                                        Text("•")
                                            .font(.system(size: 8))
                                            .foregroundStyle(YMTheme.fg40)
                                    }
                                }
                            }
                            .clipped()
                        } else if !track.artistsString.isEmpty {
                            Text(track.artistsString)
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(YMTheme.fg60)
                                .lineLimit(1)
                        }
                    }
                    .layoutPriority(1)

                    Spacer()

                    LyricsLikeButton(track: track, compact: true)
                }
                .padding(.horizontal, 24)
                .padding(.bottom, 14)
            }

            lyricsViewport
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    // MARK: - Lyrics Content Viewport

    @ViewBuilder
    private var lyricsViewport: some View {
        Group {
            if isLoading {
                loadingView
            } else if let error = errorMessage {
                errorView(error)
            } else if let synced = syncedLyrics, !synced.isEmpty {
                SyncedKaraokeListView(
                    synced: synced,
                    themeId: themeManager.currentTheme.rawValue,
                    themeKey: YMTheme.themeRevisionKey,
                    isPlayingThisTrack: isShowingPlayingTrack
                )
                .id(currentTrack?.id ?? "")
            } else if let lyrics = supplement?.lyrics, !lyrics.displayText.isEmpty {
                staticLyricsView(text: lyrics.displayText)
            } else {
                emptyView
            }
        }
    }

    // MARK: - Static Lyrics Fallback View (Native AppKit NSScrollView)

    @ViewBuilder
    private func staticLyricsView(text: String) -> some View {
        NativeStaticLyricsView(
            text: text,
            themeKey: YMTheme.themeRevisionKey
        )
    }

    // MARK: - State Views

    @ViewBuilder
    private var loadingView: some View {
        VStack(spacing: 14) {
            ProgressView()
                .scaleEffect(1.2)
            Text("Загрузка текста песни...")
                .font(.caption)
                .foregroundStyle(YMTheme.fg60)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    @ViewBuilder
    private func errorView(_ msg: String) -> some View {
        VStack(spacing: 12) {
            Image(systemName: "quote.bubble")
                .font(.system(size: 36))
                .foregroundStyle(YMTheme.fg40)
            Text(msg)
                .font(.subheadline)
                .foregroundStyle(YMTheme.fg80)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 32)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    @ViewBuilder
    private var emptyView: some View {
        VStack(spacing: 12) {
            Image(systemName: "quote.bubble")
                .font(.system(size: 36))
                .foregroundStyle(YMTheme.fg40)
            Text("К сожалению, текст для этого трека пока не добавлен в Яндекс Музыку.")
                .font(.subheadline)
                .foregroundStyle(YMTheme.fg80)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 32)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - Helpers & Async Loading

    private func navigateAndDismiss(to route: AppRoute) {
        withAnimation(.spring(response: 0.35, dampingFraction: 0.82)) {
            coordinator.isLyricsPresented = false
            coordinator.lyricsTrack = nil
        }
        coordinator.navigate(to: route)
    }

    private func loadBackdropImageAsync() async {
        guard let coverUri = currentTrack?.effectiveCoverUri, !coverUri.isEmpty else {
            blurredBackdropImage = nil
            blurredBackdropUri = nil
            return
        }
        if blurredBackdropUri == coverUri && blurredBackdropImage != nil {
            return
        }

        let requestedUri = coverUri
        let blurred = await YMBackdropBlurProcessor.shared.blurredImage(for: requestedUri, radius: 14.0)
        guard !Task.isCancelled, currentTrack?.effectiveCoverUri == requestedUri else { return }

        blurredBackdropImage = blurred
        blurredBackdropUri = requestedUri
    }

    private func loadLyricsAsync() async {
        guard let track = currentTrack else {
            isLoading = false
            syncedLyrics = nil
            supplement = nil
            errorMessage = "Сейчас ничего не воспроизводится."
            return
        }

        let requestedTrackId = track.id
        isLoading = true
        errorMessage = nil
        syncedLyrics = nil
        supplement = nil

        // 1. Attempt to fetch synced LRC lyrics (cached in memory for instant mode switching)
        do {
            if let synced = try await networkClient.fetchTrackLyricsLRC(trackId: requestedTrackId), !synced.isEmpty {
                guard !Task.isCancelled, currentTrack?.id == requestedTrackId else { return }
                self.syncedLyrics = synced
                self.isLoading = false
                return
            }
        } catch {
            // Proceed to supplement fallback
        }

        guard !Task.isCancelled, currentTrack?.id == requestedTrackId else { return }

        // 2. Fallback to track supplement for static lyrics
        do {
            let supp = try await networkClient.fetchTrackSupplement(trackId: requestedTrackId)
            guard !Task.isCancelled, currentTrack?.id == requestedTrackId else { return }
            self.supplement = supp
            self.isLoading = false
            if supp.lyrics == nil || supp.lyrics?.displayText.isEmpty == true {
                self.errorMessage = "Текст для этого трека отсутствует."
            }
        } catch {
            guard !Task.isCancelled, currentTrack?.id == requestedTrackId else { return }
            self.isLoading = false
            self.errorMessage = "Не удалось загрузить слова песни: \(error.localizedDescription)"
        }
    }
}

// MARK: - Isolated Synced Karaoke List Subview (Native AppKit NSScrollView)

/// Isolates `activeLineIndex` and `LyricsTimeObserverView` from `LyricsSheetView`,
/// so advancing to the next lyric line never re-evaluates the backdrop, artwork, or header.
/// Uses a pure AppKit `NSScrollView` + GPU `CAGradientLayer` edge fade mask so scrolling
/// stays locked at 60/120 FPS across macOS 14–27 without `SwiftUI.HostingScrollView` stutter.
private struct SyncedKaraokeListView: View {
    let synced: YMSyncedLyrics
    let themeId: String
    let themeKey: String
    let isPlayingThisTrack: Bool

    @UIState private var activeLineIndex: Int?

    init(synced: YMSyncedLyrics, themeId: String, themeKey: String, isPlayingThisTrack: Bool) {
        self.synced = synced
        self.themeId = themeId
        self.themeKey = themeKey
        self.isPlayingThisTrack = isPlayingThisTrack
        let initialIndex = isPlayingThisTrack
            ? synced.activeLineIndex(for: AudioPlayerEngine.shared.progressTracker.currentTime)
            : nil
        self._activeLineIndex = UIState(initialValue: initialIndex)
    }

    var body: some View {
        NativeKaraokeScrollView(
            lines: synced.lines,
            activeLineIndex: isPlayingThisTrack ? activeLineIndex : nil,
            isPlayingThisTrack: isPlayingThisTrack,
            themeKey: "\(themeId)_\(themeKey)",
            onSelectLine: { line in
                guard isPlayingThisTrack else { return }
                AudioPlayerEngine.shared.seek(to: line.time)
                activeLineIndex = line.id
            }
        )
        .background {
            if isPlayingThisTrack {
                LyricsTimeObserverView(
                    syncedLyrics: synced,
                    activeLineIndex: $activeLineIndex
                )
            }
        }
    }
}

// MARK: - Native AppKit Edge Fade Mask Helper

@MainActor
private func makeLyricsEdgeFadeMask() -> CAGradientLayer {
    let mask = CAGradientLayer()
    mask.colors = [
        NSColor.clear.cgColor,
        NSColor.black.cgColor,
        NSColor.black.cgColor,
        NSColor.clear.cgColor
    ]
    mask.locations = [0.0, 0.10, 0.84, 1.0]
    // Unflipped AppKit layer coordinates: y = 1.0 is top, y = 0.0 is bottom
    mask.startPoint = CGPoint(x: 0.5, y: 1.0)
    mask.endPoint = CGPoint(x: 0.5, y: 0.0)
    return mask
}

@MainActor
private final class FlippedLyricsDocumentNSView: NSView {
    override var isFlipped: Bool { true }
}

// MARK: - Native AppKit Static Lyrics ScrollView

private struct NativeStaticLyricsView: NSViewRepresentable {
    let text: String
    let themeKey: String

    func makeNSView(context: Context) -> StaticLyricsScrollContainerNSView {
        let container = StaticLyricsScrollContainerNSView()
        container.update(text: text, themeKey: themeKey)
        return container
    }

    func updateNSView(_ nsView: StaticLyricsScrollContainerNSView, context: Context) {
        nsView.update(text: text, themeKey: themeKey)
    }
}

@MainActor
private final class StaticLyricsScrollContainerNSView: NSView {
    private let scrollView = NSScrollView()
    private let documentView = FlippedLyricsDocumentNSView()
    private let textView = NSTextView()
    private let fadeMask = makeLyricsEdgeFadeMask()

    private var lastText: String?
    private var lastThemeKey: String?
    private var lastLayoutWidth: CGFloat = -1

    private static let roundedSemiboldFont: NSFont = {
        let base = NSFont.systemFont(ofSize: 20, weight: .semibold)
        if let desc = base.fontDescriptor.withDesign(.rounded),
           let rounded = NSFont(descriptor: desc, size: 20) {
            return rounded
        }
        return base
    }()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.mask = fadeMask

        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder
        scrollView.hasVerticalScroller = false
        scrollView.hasHorizontalScroller = false
        scrollView.autohidesScrollers = true
        scrollView.contentView.drawsBackground = false

        textView.isEditable = false
        textView.isSelectable = true
        textView.drawsBackground = false
        textView.backgroundColor = .clear
        textView.textContainerInset = .zero
        textView.textContainer?.lineFragmentPadding = 0
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.textContainer?.widthTracksTextView = true

        documentView.addSubview(textView)
        scrollView.documentView = documentView
        addSubview(scrollView)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        nil
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        fadeMask.frame = bounds
        CATransaction.commit()

        scrollView.frame = bounds
        let width = bounds.width
        guard width > 0 else { return }
        if abs(lastLayoutWidth - width) > 0.5 {
            relayoutDocument(width: width)
        }
    }

    func update(text: String, themeKey: String) {
        let textChanged = (lastText != text)
        guard textChanged || lastThemeKey != themeKey else { return }
        lastText = text
        lastThemeKey = themeKey

        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = 10
        paragraph.alignment = .left
        paragraph.lineBreakMode = .byWordWrapping

        let attrs: [NSAttributedString.Key: Any] = [
            .font: Self.roundedSemiboldFont,
            .foregroundColor: NSColor(YMTheme.fg80),
            .paragraphStyle: paragraph
        ]
        textView.textStorage?.setAttributedString(NSAttributedString(string: text, attributes: attrs))
        lastLayoutWidth = -1
        if bounds.width > 0 {
            relayoutDocument(width: bounds.width)
        }
        if textChanged {
            scrollView.contentView.scroll(to: .zero)
            scrollView.reflectScrolledClipView(scrollView.contentView)
        }
    }

    private func relayoutDocument(width: CGFloat) {
        lastLayoutWidth = width
        let horizontalPadding: CGFloat = 24
        let topPadding: CGFloat = 44
        let bottomPadding: CGFloat = 120
        let textWidth = max(40, width - horizontalPadding * 2)
        textView.frame = NSRect(x: horizontalPadding, y: topPadding, width: textWidth, height: 10)
        textView.textContainer?.containerSize = NSSize(width: textWidth, height: .greatestFiniteMagnitude)
        if let layoutManager = textView.layoutManager, let textContainer = textView.textContainer {
            layoutManager.ensureLayout(for: textContainer)
            let used = layoutManager.usedRect(for: textContainer)
            let textHeight = ceil(used.height)
            textView.frame = NSRect(x: horizontalPadding, y: topPadding, width: textWidth, height: textHeight)
            documentView.frame = NSRect(
                x: 0,
                y: 0,
                width: width,
                height: topPadding + textHeight + bottomPadding
            )
        }
    }
}

// MARK: - Native AppKit Karaoke ScrollView

private struct NativeKaraokeScrollView: NSViewRepresentable {
    let lines: [SyncedLyricLine]
    let activeLineIndex: Int?
    let isPlayingThisTrack: Bool
    let themeKey: String
    let onSelectLine: (SyncedLyricLine) -> Void

    func makeNSView(context: Context) -> KaraokeScrollContainerNSView {
        let container = KaraokeScrollContainerNSView()
        container.onSelectLine = onSelectLine
        container.update(
            lines: lines,
            activeLineIndex: activeLineIndex,
            isPlayingThisTrack: isPlayingThisTrack,
            themeKey: themeKey
        )
        return container
    }

    func updateNSView(_ nsView: KaraokeScrollContainerNSView, context: Context) {
        nsView.onSelectLine = onSelectLine
        nsView.update(
            lines: lines,
            activeLineIndex: activeLineIndex,
            isPlayingThisTrack: isPlayingThisTrack,
            themeKey: themeKey
        )
    }

    static func dismantleNSView(_ nsView: KaraokeScrollContainerNSView, coordinator: ()) {
        nsView.cleanup()
    }
}

@MainActor
private final class KaraokeLineRowNSView: NSView {
    let line: SyncedLyricLine
    private let textField = NSTextField(wrappingLabelWithString: "")

    override var isFlipped: Bool { true }

    private var appliedIsActive = false
    private var appliedIsPast = false
    private var appliedIsHovered = false
    private var appliedThemeKey = ""
    private var appliedScale: CGFloat = -1

    private static let roundedBoldFont: NSFont = {
        let base = NSFont.systemFont(ofSize: 22, weight: .bold)
        if let desc = base.fontDescriptor.withDesign(.rounded),
           let rounded = NSFont(descriptor: desc, size: 22) {
            return rounded
        }
        return base
    }()

    private static let paragraphStyle: NSParagraphStyle = {
        let style = NSMutableParagraphStyle()
        style.lineSpacing = 5
        style.alignment = .left
        style.lineBreakMode = .byWordWrapping
        return style
    }()

    init(line: SyncedLyricLine) {
        self.line = line
        super.init(frame: .zero)
        wantsLayer = true

        textField.wantsLayer = true
        textField.isEditable = false
        textField.isSelectable = false
        textField.isBezeled = false
        textField.drawsBackground = false
        textField.backgroundColor = .clear
        textField.maximumNumberOfLines = 0
        textField.usesSingleLineMode = false
        textField.cell?.wraps = true
        textField.attributedStringValue = NSAttributedString(
            string: line.text,
            attributes: [
                .font: Self.roundedBoldFont,
                .paragraphStyle: Self.paragraphStyle
            ]
        )
        addSubview(textField)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        nil
    }

    func measureHeight(forRowWidth rowWidth: CGFloat) -> CGFloat {
        let horizontalInset: CGFloat = 12
        let verticalInset: CGFloat = 6
        let textWidth = max(40, rowWidth - horizontalInset * 2)
        let attr = textField.attributedStringValue
        let rect = attr.boundingRect(
            with: NSSize(width: textWidth, height: .greatestFiniteMagnitude),
            options: [.usesLineFragmentOrigin, .usesFontLeading]
        )
        return ceil(rect.height) + verticalInset * 2
    }

    func layoutText(width: CGFloat, height: CGFloat) {
        let horizontalInset: CGFloat = 12
        let verticalInset: CGFloat = 6
        textField.frame = NSRect(
            x: horizontalInset,
            y: verticalInset,
            width: max(40, width - horizontalInset * 2),
            height: max(16, height - verticalInset * 2)
        )
        applyScaleTransform(scale: appliedScale > 0 ? appliedScale : 0.94, animated: false, duration: 0)
    }

    func applyVisualState(
        isActive: Bool,
        isPast: Bool,
        isHovered: Bool,
        themeKey: String,
        animated: Bool
    ) {
        let stateChanged = (appliedIsActive != isActive)
            || (appliedIsPast != isPast)
            || (appliedIsHovered != isHovered)
            || (appliedThemeKey != themeKey)
        guard stateChanged else { return }

        let activeChanged = (appliedIsActive != isActive)
        appliedIsActive = isActive
        appliedIsPast = isPast
        appliedIsHovered = isHovered
        appliedThemeKey = themeKey

        let color: NSColor
        if isActive {
            color = NSColor(YMTheme.accent)
        } else if isPast {
            color = (YMTheme.isLight ? NSColor(YMTheme.fg) : NSColor.white).withAlphaComponent(0.32)
        } else if isHovered {
            color = NSColor(YMTheme.fg).withAlphaComponent(0.92)
        } else {
            color = (YMTheme.isLight ? NSColor(YMTheme.fg) : NSColor.white).withAlphaComponent(0.56)
        }

        let targetScale: CGFloat
        if isActive {
            targetScale = 1.0
        } else if isHovered {
            targetScale = 0.97
        } else {
            targetScale = 0.94
        }

        textField.attributedStringValue = NSAttributedString(
            string: line.text,
            attributes: [
                .font: Self.roundedBoldFont,
                .foregroundColor: color,
                .paragraphStyle: Self.paragraphStyle
            ]
        )

        let duration: CFTimeInterval = activeChanged ? 0.22 : 0.14
        applyScaleTransform(scale: targetScale, animated: animated, duration: duration)
    }

    private func applyScaleTransform(scale: CGFloat, animated: Bool, duration: CFTimeInterval) {
        appliedScale = scale
        guard let tfLayer = textField.layer else { return }
        let midY = textField.bounds.height * 0.5
        var target = CATransform3DIdentity
        target = CATransform3DTranslate(target, 0, midY, 0)
        target = CATransform3DScale(target, scale, scale, 1)
        target = CATransform3DTranslate(target, 0, -midY, 0)

        if animated && duration > 0 {
            let from = tfLayer.presentation()?.transform ?? tfLayer.transform
            let anim = CABasicAnimation(keyPath: "transform")
            anim.fromValue = from
            anim.toValue = target
            anim.duration = duration
            anim.timingFunction = CAMediaTimingFunction(name: .easeOut)
            tfLayer.add(anim, forKey: "ym.karaoke.scale")
        } else {
            tfLayer.removeAnimation(forKey: "ym.karaoke.scale")
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        tfLayer.transform = target
        CATransaction.commit()
    }
}

@MainActor
private final class KaraokeDocumentNSView: NSView {
    override var isFlipped: Bool { true }

    var onHoverChanged: ((Int?) -> Void)?
    var onClickLine: ((SyncedLyricLine) -> Void)?
    var rowViews: [KaraokeLineRowNSView] = []

    private var trackingAreaRef: NSTrackingArea?
    private var lastHoveredIndex: Int?

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingAreaRef {
            removeTrackingArea(existing)
        }
        let area = NSTrackingArea(
            rect: .zero,
            options: [.mouseEnteredAndExited, .mouseMoved, .activeInKeyWindow, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingAreaRef = area
    }

    private func rowIndex(at localPoint: NSPoint) -> Int? {
        for (idx, row) in rowViews.enumerated() {
            if row.frame.contains(localPoint) {
                return idx
            }
        }
        return nil
    }

    override func mouseMoved(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        let idx = rowIndex(at: pt)
        if idx != lastHoveredIndex {
            lastHoveredIndex = idx
            onHoverChanged?(idx)
            if idx != nil {
                NSCursor.pointingHand.set()
            } else {
                NSCursor.arrow.set()
            }
        }
    }

    override func mouseExited(with event: NSEvent) {
        resetHover()
    }

    func resetHover() {
        if lastHoveredIndex != nil {
            lastHoveredIndex = nil
            onHoverChanged?(nil)
            NSCursor.arrow.set()
        }
    }

    override func mouseDown(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        if let idx = rowIndex(at: pt), rowViews.indices.contains(idx) {
            onClickLine?(rowViews[idx].line)
        }
    }
}

@MainActor
private final class KaraokeScrollContainerNSView: NSView {
    var onSelectLine: ((SyncedLyricLine) -> Void)?

    private let scrollView = NSScrollView()
    private let documentView = KaraokeDocumentNSView()
    private let fadeMask = makeLyricsEdgeFadeMask()

    private var lines: [SyncedLyricLine] = []
    private var rowViews: [KaraokeLineRowNSView] = []
    private var activeLineIndex: Int?
    private var hoveredRowIndex: Int?
    private var isPlayingThisTrack = false
    private var themeKey = ""
    private var lastLayoutWidth: CGFloat = -1
    private var isInitialScrollPositioned = false
    private var isUserScrollingLyrics = false
    private var resumeAutoScrollTask: Task<Void, Never>?
    private var scrollObservers: [any NSObjectProtocol] = []

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.mask = fadeMask

        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder
        scrollView.hasVerticalScroller = false
        scrollView.hasHorizontalScroller = false
        scrollView.autohidesScrollers = true
        scrollView.contentView.drawsBackground = false
        scrollView.documentView = documentView
        addSubview(scrollView)

        documentView.onHoverChanged = { [weak self] nextHover in
            guard let self else { return }
            let oldHover = self.hoveredRowIndex
            self.hoveredRowIndex = nextHover
            if let oldHover, self.rowViews.indices.contains(oldHover) {
                self.updateRowVisual(at: oldHover, animated: true)
            }
            if let nextHover, self.rowViews.indices.contains(nextHover) {
                self.updateRowVisual(at: nextHover, animated: true)
            }
        }

        documentView.onClickLine = { [weak self] line in
            guard let self, self.isPlayingThisTrack else { return }
            self.resumeAutoScrollTask?.cancel()
            self.resumeAutoScrollTask = nil
            self.isUserScrollingLyrics = false
            self.onSelectLine?(line)
            self.scrollToLine(id: line.id, animated: true)
        }

        let startObs = NotificationCenter.default.addObserver(
            forName: NSScrollView.willStartLiveScrollNotification,
            object: scrollView,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.pauseAutoScrollTemporarily()
            }
        }
        let liveObs = NotificationCenter.default.addObserver(
            forName: NSScrollView.didLiveScrollNotification,
            object: scrollView,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.pauseAutoScrollTemporarily()
            }
        }
        scrollObservers = [startObs, liveObs]
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        nil
    }

    func cleanup() {
        resumeAutoScrollTask?.cancel()
        resumeAutoScrollTask = nil
        documentView.resetHover()
        for obs in scrollObservers {
            NotificationCenter.default.removeObserver(obs)
        }
        scrollObservers.removeAll()
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        fadeMask.frame = bounds
        CATransaction.commit()

        scrollView.frame = bounds
        let width = bounds.width
        guard width > 0 else { return }
        if abs(lastLayoutWidth - width) > 0.5 {
            relayoutRows(width: width)
        }
        if !isInitialScrollPositioned && lastLayoutWidth > 0 && bounds.height > 0 {
            if let targetId = activeLineIndex {
                scrollToLine(id: targetId, animated: false)
            }
            isInitialScrollPositioned = true
        }
    }

    func update(
        lines: [SyncedLyricLine],
        activeLineIndex: Int?,
        isPlayingThisTrack: Bool,
        themeKey: String
    ) {
        let linesChanged = (self.lines != lines)
        let activeChanged = (self.activeLineIndex != activeLineIndex)
        let playingChanged = (self.isPlayingThisTrack != isPlayingThisTrack)
        let themeChanged = (self.themeKey != themeKey)

        let oldActive = self.activeLineIndex
        self.lines = lines
        self.activeLineIndex = activeLineIndex
        self.isPlayingThisTrack = isPlayingThisTrack
        self.themeKey = themeKey

        if linesChanged {
            rebuildRows()
            lastLayoutWidth = -1
            isInitialScrollPositioned = false
            if bounds.width > 0 {
                relayoutRows(width: bounds.width)
            }
        }

        if linesChanged || playingChanged || themeChanged {
            for idx in rowViews.indices {
                updateRowVisual(at: idx, animated: false)
            }
        } else if activeChanged {
            if let old = oldActive, let next = activeLineIndex,
               let oldPos = rowViews.firstIndex(where: { $0.line.id == old }),
               let nextPos = rowViews.firstIndex(where: { $0.line.id == next }) {
                let low = min(oldPos, nextPos)
                let high = max(oldPos, nextPos)
                for idx in low...high {
                    updateRowVisual(at: idx, animated: (idx == oldPos || idx == nextPos))
                }
            } else {
                for idx in rowViews.indices {
                    updateRowVisual(at: idx, animated: true)
                }
            }
        }

        if (activeChanged || linesChanged),
           let targetId = activeLineIndex,
           !isUserScrollingLyrics,
           lastLayoutWidth > 0,
           bounds.height > 0 {
            if !isInitialScrollPositioned {
                scrollToLine(id: targetId, animated: false)
                isInitialScrollPositioned = true
            } else {
                scrollToLine(id: targetId, animated: true)
            }
        }
    }

    private func rebuildRows() {
        documentView.resetHover()
        for row in rowViews {
            row.removeFromSuperview()
        }
        rowViews = lines.map { line in
            let row = KaraokeLineRowNSView(line: line)
            documentView.addSubview(row)
            return row
        }
        documentView.rowViews = rowViews
        hoveredRowIndex = nil
    }

    private func relayoutRows(width: CGFloat) {
        lastLayoutWidth = width
        let horizontalPadding: CGFloat = 16
        let topPadding: CGFloat = 84
        let bottomPadding: CGFloat = 160
        let rowSpacing: CGFloat = 14
        let rowWidth = max(60, width - horizontalPadding * 2)

        var y = topPadding
        for (idx, row) in rowViews.enumerated() {
            let h = row.measureHeight(forRowWidth: rowWidth)
            row.frame = NSRect(x: horizontalPadding, y: y, width: rowWidth, height: h)
            row.layoutText(width: rowWidth, height: h)
            y += h
            if idx < rowViews.count - 1 {
                y += rowSpacing
            }
        }
        documentView.frame = NSRect(x: 0, y: 0, width: width, height: y + bottomPadding)
    }

    private func updateRowVisual(at index: Int, animated: Bool) {
        guard rowViews.indices.contains(index) else { return }
        let row = rowViews[index]
        let isActive = isPlayingThisTrack && (row.line.id == activeLineIndex)
        let isPast = isPlayingThisTrack && (activeLineIndex != nil) && (row.line.id < activeLineIndex!)
        let isHovered = (hoveredRowIndex == index)
        row.applyVisualState(
            isActive: isActive,
            isPast: isPast,
            isHovered: isHovered,
            themeKey: themeKey,
            animated: animated
        )
    }

    private func scrollToLine(id: Int, animated: Bool) {
        guard let row = rowViews.first(where: { $0.line.id == id }) else { return }
        let clipView = scrollView.contentView
        let viewportHeight = clipView.bounds.height
        guard viewportHeight > 0 else { return }
        let maxY = max(0, documentView.bounds.height - viewportHeight)
        let targetY = min(maxY, max(0, row.frame.midY - viewportHeight * 0.5))
        let targetOrigin = NSPoint(x: 0, y: targetY)
        if animated {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.34
                context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                clipView.animator().setBoundsOrigin(targetOrigin)
            }
        } else {
            clipView.scroll(to: targetOrigin)
            scrollView.reflectScrolledClipView(clipView)
        }
    }

    private func pauseAutoScrollTemporarily() {
        guard isPlayingThisTrack else { return }
        isUserScrollingLyrics = true
        resumeAutoScrollTask?.cancel()
        resumeAutoScrollTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 3_500_000_000)
            guard let self, !Task.isCancelled else { return }
            self.isUserScrollingLyrics = false
            self.resumeAutoScrollTask = nil
        }
    }
}

// MARK: - Isolated Playback Time Observer

/// Dedicated 0x0 observer view isolating `PlaybackProgressTracker.currentTime` subscriptions.
private struct LyricsTimeObserverView: View {
    let syncedLyrics: YMSyncedLyrics
    @Binding var activeLineIndex: Int?
    @UIState private var progressTracker = AudioPlayerEngine.shared.progressTracker

    var body: some View {
        Color.clear
            .frame(width: 0, height: 0)
            .onChange(of: progressTracker.currentTime) { _, newTime in
                let newIndex = syncedLyrics.activeLineIndex(for: newTime)
                if newIndex != activeLineIndex {
                    activeLineIndex = newIndex
                }
            }
    }
}

// MARK: - Isolated Lyrics Like Button

private struct LyricsLikeButton: View {
    let track: YMTrack
    let compact: Bool

    @UIState private var likesService = LikesService.shared

    var body: some View {
        let isLiked = likesService.isLiked(trackId: track.id)
        if compact {
            Button {
                Task {
                    await likesService.toggleLike(track: track)
                }
            } label: {
                Image(systemName: isLiked ? "heart.fill" : "heart")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundColor(isLiked ? YMTheme.heartRed : YMTheme.fg60)
                    .frame(width: 32, height: 32)
                    .background(Circle().fill(YMTheme.surfaceComponent))
            }
            .buttonStyle(.plain)
            .help(isLiked ? "Удалить из Мне нравится" : "Добавить в Мне нравится")
        } else {
            Button {
                Task {
                    await likesService.toggleLike(track: track)
                }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: isLiked ? "heart.fill" : "heart")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundColor(isLiked ? YMTheme.heartRed : YMTheme.fg80)
                    Text(isLiked ? "В коллекции" : "Нравится")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(YMTheme.fg80)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 7)
                .background(
                    Capsule(style: .continuous)
                        .fill(YMTheme.surfaceComponent)
                        .overlay(
                            Capsule(style: .continuous)
                                .strokeBorder(YMTheme.border, lineWidth: 1)
                        )
                )
            }
            .buttonStyle(.plain)
            .padding(.top, 6)
            .help(isLiked ? "Удалить из Мне нравится" : "Добавить в Мне нравится")
        }
    }
}
