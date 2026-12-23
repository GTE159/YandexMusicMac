import SwiftUI

/// Modern, intelligent Search view featuring quick genre exploration pills,
/// artist carousels, and high-performance tracklist tables.
public struct SearchView: View {
    @UIState private var searchText = ""
    @UIState private var activeSearchQuery = ""
    @UIState private var searchResults: [YMTrack] = []
    @UIState private var searchArtists: [YMArtist] = []
    @UIState private var searchAlbums: [YMAlbum] = []
    @UIState private var isSearching = false
    @UIState private var hasSearched = false
    @UIState private var errorMessage: String? = nil
    @UIState private var currentPage = 0
    @UIState private var canLoadMore = true
    @UIState private var isLoadingMore = false
    @UIState private var searchTask: Task<Void, Never>? = nil
    @UIState private var loadMoreTask: Task<Void, Never>? = nil
    @FocusState private var isSearchFieldFocused: Bool

    @UIState private var audioEngine = AudioPlayerEngine.shared
    @UIState private var coordinator = NavigationCoordinator.shared
    @UIState private var windowState = WindowState.shared
    private let networkClient = YMNetworkClient.shared

    private let quickGenres: [String] = [
        "Рок", "Поп", "Рэп и хип-хоп", "Электроника", "Инди", "Танцевальная", "Метал", "Саундтреки", "Джаз", "Фонк"
    ]

    public init() {}

    public var body: some View {
        let hasAnyResults = !searchResults.isEmpty || !searchArtists.isEmpty || !searchAlbums.isEmpty

        VStack(spacing: 0) {
            // Search Input Header
            HStack(spacing: 12) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(YMTheme.accent)

                TextField("Треки, артисты, альбомы...", text: $searchText)
                    .textFieldStyle(.plain)
                    .font(.system(size: 14))
                    .focused($isSearchFieldFocused)
                    .onSubmit {
                        performSearch()
                    }

                if !searchText.isEmpty {
                    Button {
                        searchTask?.cancel()
                        searchTask = nil
                        loadMoreTask?.cancel()
                        loadMoreTask = nil
                        isSearching = false
                        isLoadingMore = false
                        activeSearchQuery = ""
                        searchText = ""
                        searchResults = []
                        searchArtists = []
                        searchAlbums = []
                        hasSearched = false
                        errorMessage = nil
                        currentPage = 0
                        canLoadMore = true
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(YMTheme.fg40)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(YMTheme.surface)
                    .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(YMTheme.border, lineWidth: 1))
            )
            .padding(.horizontal, 24)
            .padding(.top, windowState.topChromeContentPadding)
            .padding(.bottom, 12)
            .background(YMWindowDragHandle())

            Divider()
                .padding(.horizontal, 24)

            if let error = errorMessage {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle")
                        .foregroundStyle(Color.red)
                    Text(error)
                        .font(.caption)
                        .foregroundStyle(Color.red)
                    Spacer()
                }
                .padding(.horizontal, 24)
                .padding(.top, 8)
            }

            // Content Area
            if isSearching && !hasAnyResults {
                VStack(spacing: 14) {
                    ProgressView()
                        .scaleEffect(1.2)
                    Text("Ищем в Яндекс Музыке...")
                        .font(.caption)
                        .foregroundStyle(YMTheme.fg40)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if !hasAnyResults {
                // Empty state or Quick Genres explore
                List {
                    if hasSearched {
                        VStack(spacing: 12) {
                            Image(systemName: "questionmark.folder")
                                .font(.system(size: 44))
                                .foregroundStyle(YMTheme.fg40)
                            Text("Ничего не найдено")
                                .font(.headline)
                                .foregroundStyle(YMTheme.fg)
                            Text("Попробуйте изменить поисковый запрос или проверить орфографию")
                                .font(.subheadline)
                                .foregroundStyle(YMTheme.fg60)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.top, 60)
                        .ymCleanListRow()
                    } else {
                        Text("Популярные жанры и темы")
                            .font(.system(size: 16, weight: .bold))
                            .foregroundStyle(YMTheme.fg)
                            .padding(.horizontal, 24)
                            .padding(.top, 20)
                            .ymCleanListRow(insets: EdgeInsets(top: 0, leading: 0, bottom: 20, trailing: 0))

                        // Quick Genre Grid
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 120, maximum: 160), spacing: 12)], spacing: 12) {
                            ForEach(quickGenres, id: \.self) { genre in
                                Button {
                                    searchText = genre
                                    performSearch()
                                } label: {
                                    HStack {
                                        Text(genre)
                                            .font(.system(size: 13, weight: .semibold))
                                            .foregroundStyle(YMTheme.fg)
                                        Spacer()
                                        Image(systemName: "chevron.right")
                                            .font(.system(size: 10))
                                            .foregroundStyle(YMTheme.fg40)
                                    }
                                    .padding(.horizontal, 14)
                                    .padding(.vertical, 12)
                                    .background(
                                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                                            .fill(YMTheme.surface)
                                            .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(YMTheme.border, lineWidth: 1))
                                    )
                                    .ymCardHover(cornerRadius: 10, scale: 1.03)
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .padding(.horizontal, 24)
                        .ymCleanListRow()
                    }
                }
                .ymCleanListStyle()
            } else {
                let bottomInset = NativeTrackRowMetrics.bottomInset(
                    isAbovePlayerLyricsVisible: coordinator.isLyricsPresented && coordinator.lyricsPosition == .abovePlayer
                )

                NativeTrackTableView(
                    tracks: searchResults,
                    showAlbum: true,
                    isCompactWidth: windowState.isCompactWidth,
                    isMiniWidth: windowState.isMiniWidth,
                    themeKey: YMTheme.themeRevisionKey,
                    horizontalPadding: 16,
                    topScrollerInset: 0,
                    bottomInset: bottomInset,
                    isLoadingMore: isLoadingMore,
                    onPlayTrack: { track in
                        isSearchFieldFocused = false
                        resignSearchFieldResponderIfNeeded()
                        audioEngine.isWaveMode = false
                        if let idx = searchResults.firstIndex(where: { $0.id == track.id }) {
                            audioEngine.setQueue(searchResults, startingAt: idx)
                            let capturedQuery = activeSearchQuery
                            if !capturedQuery.isEmpty && canLoadMore {
                                var nextPage = currentPage + 1
                                let client = networkClient
                                audioEngine.attachQueueContinuation { existingIds in
                                    guard let pageTracks = try? await client.searchTracks(query: capturedQuery, page: nextPage),
                                          !pageTracks.isEmpty else {
                                        return []
                                    }
                                    nextPage += 1
                                    return pageTracks.filter { !existingIds.contains($0.id) }
                                }
                            }
                        }
                    },
                    onLoadMore: {
                        Task {
                            await loadMoreSearchResults()
                        }
                    }
                ) {
                    VStack(alignment: .leading, spacing: 0) {
                        // Artists Carousel if any match
                        if !searchArtists.isEmpty {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Исполнители")
                                    .font(.system(size: 16, weight: .bold))
                                    .foregroundStyle(YMTheme.fg)
                                    .padding(.horizontal, 24)

                                YMHorizontalCarousel(resetKey: activeSearchQuery) {
                                    HStack(spacing: 16) {
                                        ForEach(searchArtists) { artist in
                                            YMArtistCard(artist: artist) {
                                                coordinator.navigate(to: .artist(id: artist.id, name: artist.name))
                                            }
                                        }
                                    }
                                    .padding(.horizontal, 24)
                                    .padding(.top, 10)
                                    .padding(.bottom, 8)
                                }
                            }
                            .padding(.top, 14)
                            .padding(.bottom, 20)
                        }

                        // Albums Carousel if any match
                        if !searchAlbums.isEmpty {
                            VStack(alignment: .leading, spacing: 4) {
                                Text("Альбомы")
                                    .font(.system(size: 16, weight: .bold))
                                    .foregroundStyle(YMTheme.fg)
                                    .padding(.horizontal, 24)

                                YMHorizontalCarousel(resetKey: activeSearchQuery) {
                                    HStack(spacing: 16) {
                                        ForEach(searchAlbums) { album in
                                            YMAlbumCard(
                                                album: album,
                                                onPlay: {
                                                    Task {
                                                        do {
                                                            let albumData = try await networkClient.fetchAlbumWithTracks(albumId: album.id)
                                                            let tracks = albumData.volumes.flatMap { $0 }
                                                            if !tracks.isEmpty {
                                                                await MainActor.run {
                                                                    audioEngine.isWaveMode = false
                                                                    audioEngine.assignQueue(tracks, startingAt: 0)
                                                                }
                                                            }
                                                        } catch {
                                                            print("[SearchView] Failed to play album: \(error)")
                                                        }
                                                    }
                                                },
                                                onSelect: {
                                                    coordinator.navigate(to: .album(id: album.id, title: album.title))
                                                }
                                            )
                                        }
                                    }
                                    .padding(.horizontal, 24)
                                    .padding(.vertical, 12)
                                }
                            }
                            .padding(.top, searchArtists.isEmpty ? 14 : 0)
                            .padding(.bottom, 20)
                        }

                        // Tracks Section Header
                        if !searchResults.isEmpty {
                            Text("Треки")
                                .font(.system(size: 16, weight: .bold))
                                .foregroundStyle(YMTheme.fg)
                                .padding(.horizontal, 24)
                                .padding(.top, (searchArtists.isEmpty && searchAlbums.isEmpty) ? 14 : 0)
                                .padding(.bottom, 10)

                            NativeTrackTableHeaderRow(
                                showAlbum: true,
                                isCompactWidth: windowState.isCompactWidth,
                                isMiniWidth: windowState.isMiniWidth,
                                horizontalPadding: 16
                            )
                        }
                    }
                }
                .ignoresSafeArea(.container, edges: .bottom)
            }
        }
        .ymScreenBackground()
        .onAppear {
            if coordinator.path.isEmpty {
                isSearchFieldFocused = true
            }
        }
        .onChange(of: coordinator.path) { _, newPath in
            if !newPath.isEmpty {
                isSearchFieldFocused = false
                resignSearchFieldResponderIfNeeded()
            }
        }
        .onChange(of: coordinator.selectedSection) { _, newSection in
            if newSection != .search {
                isSearchFieldFocused = false
                resignSearchFieldResponderIfNeeded()
            }
        }
        .onDisappear {
            isSearchFieldFocused = false
            resignSearchFieldResponderIfNeeded()
            searchTask?.cancel()
            searchTask = nil
            loadMoreTask?.cancel()
            loadMoreTask = nil
        }
    }

    private func resignSearchFieldResponderIfNeeded() {
        guard let window = NSApp.keyWindow ?? NSApp.mainWindow,
              WindowState.shared.isValidAppWindow(window),
              window.firstResponder is NSTextView || window.firstResponder is NSTextField else {
            return
        }
        window.makeFirstResponder(window.contentView)
    }

    private func performSearch() {
        let trimmed = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        searchTask?.cancel()
        loadMoreTask?.cancel()
        isLoadingMore = false
        isSearching = true
        hasSearched = true
        errorMessage = nil
        currentPage = 0
        canLoadMore = true
        activeSearchQuery = trimmed

        searchTask = Task {
            do {
                let fullResult = try await networkClient.searchAll(query: trimmed, page: 0)
                guard !Task.isCancelled, self.activeSearchQuery == trimmed else { return }
                await MainActor.run {
                    self.searchResults = fullResult.tracks
                    self.searchArtists = fullResult.artists
                    self.searchAlbums = fullResult.albums
                    self.isSearching = false
                    if fullResult.tracks.count < 20 {
                        self.canLoadMore = false
                    }
                }
            } catch {
                guard !Task.isCancelled, self.activeSearchQuery == trimmed else { return }
                await MainActor.run {
                    self.errorMessage = error.localizedDescription
                    self.isSearching = false
                }
            }
        }
    }

    private func loadMoreSearchResults() async {
        guard canLoadMore, !isLoadingMore, !isSearching else { return }
        let query = activeSearchQuery
        guard !query.isEmpty else { return }

        isLoadingMore = true
        let nextPage = currentPage + 1

        loadMoreTask = Task {
            do {
                let nextBatch = try await networkClient.searchTracks(query: query, page: nextPage)
                guard !Task.isCancelled, self.activeSearchQuery == query else { return }
                await MainActor.run {
                    if nextBatch.isEmpty {
                        self.canLoadMore = false
                    } else {
                        let existingIds = Set(self.searchResults.map(\.id))
                        let uniqueNew = nextBatch.filter { !existingIds.contains($0.id) }
                        self.searchResults.append(contentsOf: uniqueNew)
                        self.currentPage = nextPage
                        if nextBatch.count < 20 {
                            self.canLoadMore = false
                        }
                    }
                    self.isLoadingMore = false
                }
            } catch {
                guard !Task.isCancelled, self.activeSearchQuery == query else { return }
                await MainActor.run {
                    self.isLoadingMore = false
                }
            }
        }
        await loadMoreTask?.value
    }
}
