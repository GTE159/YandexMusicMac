import SwiftUI

/// Paginated "All Tracks" view for an artist, backed by `/artists/{id}/tracks`
/// with automatic scroll pagination and playback queue continuation.
public struct ArtistAllTracksView: View {
    public let artistId: String
    public let artistName: String

    @UIState private var tracks: [YMTrack] = []
    @UIState private var seenTrackIds: Set<String> = []
    @UIState private var currentPage: Int = 0
    @UIState private var totalTracksCount: Int? = nil
    @UIState private var canLoadMore: Bool = true
    @UIState private var isInitialLoading: Bool = true
    @UIState private var isLoadingMore: Bool = false
    @UIState private var errorMessage: String? = nil
    @UIState private var loadTask: Task<Void, Never>? = nil
    @UIState private var isScrolled: Bool = false

    @UIState private var audioEngine = AudioPlayerEngine.shared
    @UIState private var coordinator = NavigationCoordinator.shared
    @UIState private var windowState = WindowState.shared
    private let networkClient = YMNetworkClient.shared
    private let pageSize = 30

    public init(artistId: String, artistName: String) {
        self.artistId = artistId
        self.artistName = artistName
    }

    public var body: some View {
        let bottomInset = NativeTrackRowMetrics.bottomInset(
            isAbovePlayerLyricsVisible: coordinator.isLyricsPresented && coordinator.lyricsPosition == .abovePlayer
        )

        NativeTrackTableView(
            tracks: tracks,
            showAlbum: true,
            isCompactWidth: windowState.isCompactWidth,
            isMiniWidth: windowState.isMiniWidth,
            themeKey: YMTheme.themeRevisionKey,
            horizontalPadding: NativeTrackRowMetrics.defaultHorizontalPadding,
            topScrollerInset: 44,
            bottomInset: bottomInset,
            isLoadingMore: isLoadingMore,
            onPlayTrack: { track in
                audioEngine.isWaveMode = false
                if let index = tracks.firstIndex(where: { $0.id == track.id }) {
                    audioEngine.setQueue(tracks, startingAt: index)
                    attachArtistQueueContinuation()
                }
            },
            onLoadMore: {
                loadNextPageIfNeeded()
            },
            onScrollOffsetChange: { scrollY in
                let threshold: CGFloat = 72
                let hysteresis: CGFloat = 6
                let next = isScrolled ? (scrollY > threshold - hysteresis) : (scrollY > threshold + hysteresis)
                if next != isScrolled {
                    isScrolled = next
                }
            }
        ) {
            VStack(alignment: .leading, spacing: 0) {
                headerSection
                    .padding(.horizontal, windowState.isMiniWidth ? 16 : 24)
                    .padding(.top, 54)
                    .padding(.bottom, 20)

                if isInitialLoading && tracks.isEmpty {
                    VStack(spacing: 14) {
                        ProgressView()
                            .scaleEffect(1.2)
                        Text("Загрузка треков исполнителя...")
                            .font(.caption)
                            .foregroundStyle(YMTheme.fg40)
                    }
                    .frame(maxWidth: .infinity, minHeight: 240)
                } else if let error = errorMessage, tracks.isEmpty {
                    VStack(spacing: 14) {
                        Image(systemName: "exclamationmark.triangle")
                            .font(.system(size: 32))
                            .foregroundColor(.orange)
                        Text(error)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                        Button("Повторить") {
                            resetAndLoadFirstPage()
                        }
                        .buttonStyle(YMGlassPillButtonStyle(primary: true))
                    }
                    .frame(maxWidth: .infinity, minHeight: 240)
                } else if tracks.isEmpty {
                    VStack(spacing: 12) {
                        Image(systemName: "music.note")
                            .font(.system(size: 36))
                            .foregroundStyle(YMTheme.fg40)
                        Text("У исполнителя пока нет доступных треков")
                            .font(.subheadline)
                            .foregroundStyle(YMTheme.fg60)
                    }
                    .frame(maxWidth: .infinity, minHeight: 240)
                } else {
                    NativeTrackTableHeaderRow(
                        showAlbum: true,
                        isCompactWidth: windowState.isCompactWidth,
                        isMiniWidth: windowState.isMiniWidth,
                        horizontalPadding: NativeTrackRowMetrics.defaultHorizontalPadding
                    )
                }
            }
        }
        .ignoresSafeArea(.container, edges: .bottom)
        .overlay(alignment: .top) {
            YMStickyDetailTopBar(
                backTitle: "Назад",
                title: "\(artistName) — все треки",
                isScrolled: isScrolled
            ) {
                coordinator.pop()
            }
        }
        .ymScreenBackground()
        .task(id: artistId) {
            isScrolled = false
            resetAndLoadFirstPage()
        }
        .onDisappear {
            loadTask?.cancel()
            loadTask = nil
        }
    }

    @ViewBuilder
    private var headerSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text(artistName)
                    .font(.system(size: windowState.isMiniWidth ? 22 : 28, weight: .bold))
                    .foregroundStyle(YMTheme.fg)
                    .lineLimit(2)

                HStack(spacing: 8) {
                    Text("Все треки")
                        .font(.subheadline)
                        .foregroundStyle(YMTheme.fg60)

                    if let total = totalTracksCount, total > 0 {
                        Text("• \(tracks.count) из \(total)")
                            .font(.subheadline.monospacedDigit())
                            .foregroundStyle(YMTheme.fg40)
                    } else if !tracks.isEmpty {
                        Text("• \(tracks.count)")
                            .font(.subheadline.monospacedDigit())
                            .foregroundStyle(YMTheme.fg40)
                    }
                }
            }

            HStack(spacing: 10) {
                Button {
                    guard !tracks.isEmpty else { return }
                    audioEngine.isWaveMode = false
                    audioEngine.setQueue(tracks, startingAt: 0)
                    attachArtistQueueContinuation()
                } label: {
                    Label("Слушать всё", systemImage: "play.fill")
                }
                .buttonStyle(YMGlassPillButtonStyle(primary: true, height: 32))
                .disabled(tracks.isEmpty)

                Button {
                    guard !tracks.isEmpty else { return }
                    audioEngine.playShuffled(tracks)
                    attachArtistQueueContinuation()
                } label: {
                    Label("Перемешать", systemImage: "shuffle")
                }
                .buttonStyle(YMGlassPillButtonStyle(primary: false, height: 32))
                .disabled(tracks.isEmpty)
            }
        }
    }

    private func resetAndLoadFirstPage() {
        loadTask?.cancel()
        tracks = []
        seenTrackIds = []
        currentPage = 0
        totalTracksCount = nil
        canLoadMore = true
        isInitialLoading = true
        isLoadingMore = false
        errorMessage = nil
        loadPage(0, isInitial: true)
    }

    private func loadNextPageIfNeeded() {
        guard !isInitialLoading, !isLoadingMore, canLoadMore else { return }
        loadPage(currentPage, isInitial: false)
    }

    private func loadPage(_ page: Int, isInitial: Bool) {
        loadTask?.cancel()
        if isInitial {
            isInitialLoading = true
        } else {
            isLoadingMore = true
        }
        let targetArtistId = artistId
        let size = pageSize

        loadTask = Task {
            do {
                let response = try await networkClient.fetchArtistTracksPage(
                    artistId: targetArtistId,
                    page: page,
                    pageSize: size
                )
                guard !Task.isCancelled else { return }

                await MainActor.run {
                    guard self.artistId == targetArtistId else { return }
                    let newUnique = response.tracks.filter { track in
                        guard !track.isPlaceholder && !track.isSpacer else { return false }
                        return seenTrackIds.insert(track.id).inserted
                    }
                    self.tracks.append(contentsOf: newUnique)
                    self.currentPage = page + 1
                    if let total = response.pager?.total {
                        self.totalTracksCount = total
                        self.canLoadMore = self.tracks.count < total && !response.tracks.isEmpty
                    } else {
                        self.canLoadMore = response.tracks.count >= size
                    }
                    self.isInitialLoading = false
                    self.isLoadingMore = false
                    self.errorMessage = nil
                }
            } catch {
                guard !Task.isCancelled else { return }
                await MainActor.run {
                    guard self.artistId == targetArtistId else { return }
                    if isInitial {
                        self.errorMessage = "Не удалось загрузить треки: \(error.localizedDescription)"
                    }
                    self.isInitialLoading = false
                    self.isLoadingMore = false
                }
            }
        }
    }

    private func attachArtistQueueContinuation() {
        guard canLoadMore else { return }
        let client = networkClient
        let targetArtistId = artistId
        let size = pageSize
        var nextPage = currentPage
        var hasMore = canLoadMore

        audioEngine.attachQueueContinuation { existingIds in
            guard hasMore else { return [] }
            while hasMore {
                let pageToFetch = nextPage
                nextPage += 1
                guard let response = try? await client.fetchArtistTracksPage(
                    artistId: targetArtistId,
                    page: pageToFetch,
                    pageSize: size
                ) else {
                    hasMore = false
                    return []
                }

                let unique = response.tracks.filter { track in
                    !track.isPlaceholder && !track.isSpacer && !existingIds.contains(track.id)
                }

                if let total = response.pager?.total {
                    let loadedCountEstimate = (pageToFetch + 1) * size
                    hasMore = loadedCountEstimate < total && !response.tracks.isEmpty
                } else {
                    hasMore = response.tracks.count >= size
                }

                if !unique.isEmpty {
                    return unique
                }
            }
            return []
        }
    }
}
