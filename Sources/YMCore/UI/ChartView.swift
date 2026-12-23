import SwiftUI
import AppKit

/// Chart (Чарт) view showing the Top 100 most popular tracks in Yandex Music with positions, shifts, and rich actions.
/// Uses pure AppKit `NativeTrackTableView` with `NativeTrackChartBadge` rank/shift indicators.
public struct ChartView: View {
    @UIState private var chartItems: [YMChartItem] = []
    @UIState private var cachedChartTracks: [YMTrack] = []
    @UIState private var cachedChartBadges: [NativeTrackChartBadge] = []
    @UIState private var isLoading = true
    @UIState private var errorMessage: String? = nil
    @UIState private var isScrolled = false

    @UIState private var audioEngine = AudioPlayerEngine.shared
    @UIState private var coordinator = NavigationCoordinator.shared
    @UIState private var windowState = WindowState.shared
    private let networkClient = YMNetworkClient.shared

    public init() {}

    private var chartTracks: [YMTrack] {
        if !cachedChartTracks.isEmpty {
            return cachedChartTracks
        }
        return chartItems.compactMap(\.track)
    }

    private var isAbovePlayerLyricsVisible: Bool {
        coordinator.isLyricsPresented && coordinator.lyricsPosition == .abovePlayer
    }

    public var body: some View {
        let isCompactWidth = windowState.isCompactWidth
        let isMiniWidth = windowState.isMiniWidth
        let bottomInset = NativeTrackRowMetrics.bottomInset(isAbovePlayerLyricsVisible: isAbovePlayerLyricsVisible)

        Group {
            if isLoading {
                VStack(spacing: 16) {
                    ProgressView()
                        .scaleEffect(1.2)
                    Text("Загрузка чарта...")
                        .font(.caption)
                        .foregroundStyle(YMTheme.fg40)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let error = errorMessage {
                VStack(spacing: 14) {
                    Image(systemName: "exclamationmark.triangle")
                        .font(.system(size: 32))
                        .foregroundColor(.orange)
                    Text(error)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    Button("Повторить") {
                        loadChart()
                    }
                    .buttonStyle(YMGlassPillButtonStyle(primary: true))
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                NativeTrackTableView(
                    tracks: chartTracks,
                    showAlbum: true,
                    isCompactWidth: isCompactWidth,
                    isMiniWidth: isMiniWidth,
                    themeKey: YMTheme.themeRevisionKey,
                    horizontalPadding: NativeTrackRowMetrics.defaultHorizontalPadding,
                    topScrollerInset: 42,
                    bottomInset: bottomInset,
                    chartBadges: cachedChartBadges,
                    onPlayTrack: { track in
                        audioEngine.isWaveMode = false
                        if let index = chartTracks.firstIndex(where: { $0.id == track.id }) {
                            audioEngine.assignQueue(chartTracks, startingAt: index)
                        }
                    },
                    onScrollOffsetChange: { scrollY in
                        let threshold: CGFloat = 64
                        let hysteresis: CGFloat = 6
                        let next = isScrolled ? (scrollY > threshold - hysteresis) : (scrollY > threshold + hysteresis)
                        if next != isScrolled {
                            isScrolled = next
                        }
                    }
                ) {
                    VStack(alignment: .leading, spacing: 0) {
                        // Top Header (adaptive for narrow 440pt windows)
                        ViewThatFits(in: .horizontal) {
                            HStack(alignment: .center, spacing: 16) {
                                chartTitleBlock
                                Spacer(minLength: 12)
                                if !chartTracks.isEmpty {
                                    chartPlayButton(height: 36)
                                }
                            }

                            VStack(alignment: .leading, spacing: 12) {
                                chartTitleBlock
                                if !chartTracks.isEmpty {
                                    chartPlayButton(height: 32)
                                }
                            }
                        }
                        .padding(.horizontal, isMiniWidth ? 16 : 24)
                        .padding(.top, windowState.topChromeContentPadding)
                        .padding(.bottom, 16)

                        if !chartTracks.isEmpty {
                            NativeTrackTableHeaderRow(
                                showAlbum: true,
                                isCompactWidth: isCompactWidth,
                                isMiniWidth: isMiniWidth,
                                horizontalPadding: NativeTrackRowMetrics.defaultHorizontalPadding,
                                isChartStyle: true
                            )
                        }
                    }
                }
                .ignoresSafeArea(.container, edges: .bottom)
                .overlay(alignment: .top) {
                    YMStickyTopBar(title: "Чарт", isVisible: isScrolled)
                }
            }
        }
        .ymScreenBackground()
        .task {
            if chartItems.isEmpty {
                loadChart()
            }
        }
    }

    @ViewBuilder
    private var chartTitleBlock: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Чарт")
                .font(.system(size: windowState.isCompactWidth ? 24 : 28, weight: .bold))
                .foregroundStyle(YMTheme.fg)

            Text("Топ треков, которые прямо сейчас слушают в Яндекс Музыке")
                .font(.system(size: 13))
                .foregroundStyle(YMTheme.fg60)
                .lineLimit(2)
        }
    }

    @ViewBuilder
    private func chartPlayButton(height: CGFloat) -> some View {
        Button {
            audioEngine.isWaveMode = false
            audioEngine.assignQueue(chartTracks, startingAt: 0)
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "play.fill")
                    .font(.system(size: 12))
                Text("Слушать чарт")
                    .font(.system(size: 13, weight: .semibold))
                    .fixedSize(horizontal: true, vertical: false)
            }
        }
        .buttonStyle(YMGlassPillButtonStyle(primary: true, height: height))
    }

    private func loadChart() {
        isLoading = true
        errorMessage = nil
        Task {
            do {
                let items = try await networkClient.fetchChart()
                let validEntries = items.compactMap { item -> (item: YMChartItem, track: YMTrack)? in
                    guard let track = item.track else { return nil }
                    return (item: item, track: track)
                }
                let tracks = validEntries.map(\.track)
                let badges = validEntries.enumerated().map { index, entry in
                    NativeTrackChartBadge(
                        position: entry.item.chart?.position ?? (index + 1),
                        progress: entry.item.chart?.progress
                    )
                }
                await MainActor.run {
                    self.chartItems = items
                    self.cachedChartTracks = tracks
                    self.cachedChartBadges = badges
                    self.isLoading = false
                }
            } catch {
                await MainActor.run {
                    self.errorMessage = "Не удалось загрузить чарт: \(error.localizedDescription)"
                    self.isLoading = false
                }
            }
        }
    }
}
