import Foundation
@preconcurrency import AVFoundation
import CoreMedia
import AppKit
import Observation

/// Native Audio Player Engine for Yandex Music on macOS.
/// Runs strictly on @MainActor, manages AVPlayer, pre-fetches next tracks,
/// observes system power notifications and recovers from expired CDN links.
@Observable
@MainActor
public final class AudioPlayerEngine {
    public static let shared = AudioPlayerEngine()

    public typealias StreamResolver = @Sendable (String, YMAudioQualityPreset, YMAudioCodecPreference, Bool) async throws -> YMNetworkClient.YMResolvedAudioStream

    public struct PreparedHandoffStream: Sendable {
        public let track: YMTrack
        public let resolvedStream: YMNetworkClient.YMResolvedAudioStream
        public let positionSeconds: Double
    }

    // MARK: - State

    public let progressTracker = PlaybackProgressTracker()
    public private(set) var currentTrack: YMTrack?
    public private(set) var isPlaying: Bool = false {
        didSet {
            if oldValue != isPlaying {
                onPlaybackActivityChanged?(isPlaying)
            }
        }
    }
    public private(set) var isLoading: Bool = false
    public private(set) var queue: [YMTrack] = []
    public private(set) var currentIndex: Int = 0
    public var isWaveMode: Bool = false
    public var qualitySettings: AudioQualitySettings = .shared
    public private(set) var currentStreamInfo: YMDownloadInfo?
    public private(set) var availableStreamInfos: [YMDownloadInfo] = []

    // FlowSync v1 Single Active Owner & Remote Controller state
    public private(set) var isRemoteControlled: Bool = false
    public var repeatMode: FlowSyncRepeatMode = .off
    public private(set) var lastPlayActionAtMs: Int64?
    public private(set) var queueVersion: Int64 = 1
    public private(set) var remoteQueueWindowStart: Int = 0
    public private(set) var remoteTotalQueueCount: Int = 0
    public private(set) var remoteOutputInfo: AudioOutputInfoDTO?
    public private(set) var lastAppliedMicroFadeMs: Int?

    public var activeWaveContext: YMWaveContext = .myWaveDefault
    public var activeWaveVibe: YMWaveVibePreset = .defaultWave
    public private(set) var isShuffleEnabled: Bool = false
    @ObservationIgnored private var unshuffledQueue: [YMTrack] = []
    public var onStartCustomWaveRequested: (@Sendable (YMWaveContext, YMWaveVibePreset?) -> Void)?

    /// Hardware audio track format details (sample rate, channel layout) from AVPlayerItem or CoreAudio HAL
    public private(set) var currentAudioFormatDetails: String?

    /// CoreAudio HAL / Bit-Perfect state exposed for UI indicators & warnings
    public private(set) var isDirectHALActive: Bool = false
    public private(set) var isExclusiveHogActive: Bool = false
    public private(set) var isVolumeBypassedForBitPerfect: Bool = false
    public private(set) var activeOutputDeviceName: String? = nil
    public private(set) var activeDeviceSampleRate: Double? = nil
    public private(set) var halStatusWarning: String? = nil

    public var isSubscriptionRequiredPresented: Bool = false

    /// Checks whether the user has a valid subscription to stream or play offline audio.
    /// Returns true if playback can proceed, or false (triggering modal) if blocked.
    @discardableResult
    public func checkSubscriptionEligibility() -> Bool {
        if AuthService.shared.isAuthenticated {
            if let user = AuthService.shared.currentUser {
                if !user.hasActiveSubscription {
                    self.stopAndClear()
                    self.isSubscriptionRequiredPresented = true
                    return false
                }
            } else if let ent = AuthService.shared.cachedEntitlement,
                      (!ent.hasActiveSubscription || Date() >= ent.validUntil) {
                self.stopAndClear()
                self.isSubscriptionRequiredPresented = true
                return false
            }
        }
        return true
    }

    private static let volumeDefaultsKey = "ym_audio_player_volume"

    private static var isRunningTests: Bool {
        ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil ||
        ProcessInfo.processInfo.environment["XCTestBundlePath"] != nil ||
        ProcessInfo.processInfo.processName.localizedCaseInsensitiveContains("test") ||
        ProcessInfo.processInfo.arguments.contains(where: { $0.localizedCaseInsensitiveContains("test") })
    }

    /// Reactive stored volume property (0.0...1.0) persisted in UserDefaults so keyboard shortcuts (`⌘↑` / `⌘↓`)
    /// immediately update `PlayerBarView`'s `YMSlider` without requiring pointer hover.
    public var volume: Float {
        didSet {
            let clamped = max(0, min(1, volume))
            if volume != clamped {
                volume = clamped
                return
            }
            if isSuppressingVolumeSideEffects {
                return
            }
            if isRemoteControlled {
                onRemoteCommand?(.setVolume(clamped))
                return
            }
            applyEffectiveVolumes()
            onLocalStateChanged?()
            if Self.isRunningTests {
                UserDefaults.standard.set(clamped, forKey: Self.volumeDefaultsKey)
            } else {
                volumePersistTask?.cancel()
                volumePersistTask = Task {
                    try? await Task.sleep(nanoseconds: 250_000_000)
                    guard !Task.isCancelled else { return }
                    UserDefaults.standard.set(clamped, forKey: Self.volumeDefaultsKey)
                }
            }
        }
    }

    public var livePlaybackTimeSeconds: Double {
        isRemoteControlled ? progressTracker.currentTime : actualPlaybackTime
    }

    public var liveDurationSeconds: Double {
        if !isRemoteControlled {
            if isUsingHALForCurrentTrack, halPlayer.duration.isFinite, halPlayer.duration > 0 {
                return halPlayer.duration
            }
            if let itemDur = player.currentItem?.duration.seconds, itemDur.isFinite, itemDur > 0 {
                return itemDur
            }
        }
        if progressTracker.duration.isFinite, progressTracker.duration > 0 {
            return progressTracker.duration
        }
        return Double(max(0, currentTrack?.durationMs ?? 0)) / 1000.0
    }

    private var actualPlaybackTime: Double {
        if isUsingHALForCurrentTrack {
            let sec = halPlayer.currentTime
            if sec.isFinite && sec >= 0 {
                return sec
            }
        } else if player.currentItem != nil {
            let sec = CMTimeGetSeconds(player.currentTime())
            if sec.isFinite && sec >= 0 {
                return sec
            }
        }
        return max(lastObservedPlaybackTime, progressTracker.currentTime)
    }

    // Telemetry and UI event hooks
    public var onTrackStarted: (@Sendable (YMTrack) -> Void)?
    public var onTrackFinished: (@Sendable (YMTrack, Double) -> Void)?
    public var onTrackSkipped: (@Sendable (YMTrack, Double) -> Void)?
    public var onQueueNeedsMoreTracks: (@Sendable () -> Void)?
    public var onWaveTrackOutcome: (@MainActor (YMTrack, YMWaveTrackOutcome) -> Void)?
    public var onRemoteCommand: (@MainActor (CommandPayload) -> Void)?
    public var onLocalStateChanged: (@MainActor () -> Void)?
    public var onPlaybackActivityChanged: (@MainActor (Bool) -> Void)?

    // MARK: - Internal Player Resources & Crossfade Engine

    @ObservationIgnored private let streamResolver: StreamResolver
    @ObservationIgnored private var player = AVPlayer()
    @ObservationIgnored private var outgoingPlayer: AVPlayer?
    @ObservationIgnored private let halPlayer = CoreAudioHALPlayer()
    @ObservationIgnored private var isUsingHALForCurrentTrack: Bool = false
    @ObservationIgnored private var halPlayTask: Task<Void, Never>?
    @ObservationIgnored private var halSettingsReloadTask: Task<Void, Never>?
    @ObservationIgnored private var crossfadeTimer: Timer?
    @ObservationIgnored private var handoffFadeTask: Task<Void, Never>?
    @ObservationIgnored private var preparedHandoffStream: PreparedHandoffStream?
    @ObservationIgnored private var handoffStandbyPlayer: AVPlayer?
    @ObservationIgnored private var handoffStandbyItem: AVPlayerItem?
    @ObservationIgnored private var isSuppressingVolumeSideEffects: Bool = false
    @ObservationIgnored private var isCrossfading: Bool = false
    @ObservationIgnored private var currentFadeGain: Float = 1.0
    @ObservationIgnored private var outgoingFadeGain: Float = 0.0
    @ObservationIgnored private var crossfadeElapsedSeconds: Double = 0.0
    @ObservationIgnored private var crossfadeTotalDuration: Double = 0.0
    @ObservationIgnored private var crossfadeWaitSeconds: Double = 0.0

    @ObservationIgnored private var timeObserverToken: Any?
    @ObservationIgnored private var itemEndObserver: (any NSObjectProtocol)?
    @ObservationIgnored private var itemFailedObserver: (any NSObjectProtocol)?
    @ObservationIgnored private var itemErrorLogObserver: (any NSObjectProtocol)?
    @ObservationIgnored private var itemStalledObserver: (any NSObjectProtocol)?
    @ObservationIgnored private var itemStatusObserver: NSKeyValueObservation?
    @ObservationIgnored private var timeControlStatusObserver: NSKeyValueObservation?
    @ObservationIgnored private var stallMonitorTask: Task<Void, Never>?
    @ObservationIgnored private var sleepObserver: (any NSObjectProtocol)?
    @ObservationIgnored private var wakeObserver: (any NSObjectProtocol)?
    @ObservationIgnored private var appObservers: [any NSObjectProtocol] = []

    @ObservationIgnored private var wasPlayingBeforeSleep: Bool = false
    @ObservationIgnored private var hasPrefetchedNextTrack: Bool = false
    @ObservationIgnored private var prefetchTask: Task<Void, Never>?
    @ObservationIgnored private var loadTask: Task<Void, Never>?
    @ObservationIgnored private var eqMixTask: Task<Void, Never>?
    @ObservationIgnored private var volumePersistTask: Task<Void, Never>?
    @ObservationIgnored private var nextPreloadedStream: (trackId: String, stream: YMNetworkClient.YMResolvedAudioStream, fetchedAt: Date)?
    @ObservationIgnored private var currentStreamFetchedAt: Date = .distantPast
    @ObservationIgnored private var sleepTimestamp: Date?
    @ObservationIgnored private var failedItemsHandled: Set<ObjectIdentifier> = []
    @ObservationIgnored private var currentStreamRetryCount = 0
    @ObservationIgnored private let maxStreamRetries = 2
    @ObservationIgnored private var activeOfflineLoaderDelegate: OfflineAssetResourceLoaderDelegate?
    @ObservationIgnored private var outgoingOfflineLoaderDelegate: OfflineAssetResourceLoaderDelegate?
    @ObservationIgnored private var isCurrentItemOffline: Bool = false

    // Track played seconds for Rotor telemetry
    @ObservationIgnored private var trackStartTimestamp: Date = Date()
    @ObservationIgnored private var accumulatedPlayedSeconds: Double = 0
    @ObservationIgnored private var lastObservedPlaybackTime: Double = 0
    @ObservationIgnored private var lastPublishedProgressTime: Double = 0
    @ObservationIgnored private var lastSyncedDurationTrackId: String?
    @ObservationIgnored private var lastSyncedDuration: Double = 0
    @ObservationIgnored private var suppressNextSkipTelemetry: Bool = false
    @ObservationIgnored private var pendingWaveAdvance: Bool = false
    @ObservationIgnored private var manuallyPinnedWaveCleanIds: Set<String> = []

    // Paginated non-wave queue continuation (Favorites, Search, etc.)
    public typealias QueueContinuationProvider = @MainActor (_ existingTrackIds: Set<String>) async -> [YMTrack]
    @ObservationIgnored private var queueContinuationProvider: QueueContinuationProvider? = nil
    @ObservationIgnored private var queueContinuationTask: Task<Void, Never>? = nil
    @ObservationIgnored private var isFetchingQueueContinuation: Bool = false
    @ObservationIgnored private var pendingContinuationAdvance: Bool = false
    @ObservationIgnored private var queueGeneration: UInt64 = 0

    private var currentCollectionIdentifier: String {
        if isWaveMode {
            return "wave:\(activeWaveContext.fallbackStationId)"
        }
        if let albumId = currentTrack?.albums.first?.id, !albumId.isEmpty {
            return "album:\(albumId)"
        }
        return "queue"
    }

    public init(streamResolver: StreamResolver? = nil) {
        self.streamResolver = streamResolver ?? { trackId, preset, codec, forceRefresh in
            try await YMNetworkClient.shared.resolveAudioStream(
                for: trackId,
                preset: preset,
                codecPreference: codec,
                forceRefresh: forceRefresh
            )
        }
        if UserDefaults.standard.object(forKey: Self.volumeDefaultsKey) != nil {
            let saved = UserDefaults.standard.float(forKey: Self.volumeDefaultsKey)
            self.volume = max(0, min(1, saved))
        } else {
            self.volume = 1.0
        }
        applyEffectiveVolumes()
        _ = EqualizerSettings.shared
        ProgressiveHTTPAudioDataSource.cleanupStaleTempFiles()
        setupHALCallbacks()
        setupSystemObservers()
        setupTimeObserver()
    }

    public func cleanup() {
        cancelCrossfade(stopOutgoing: true)
        handoffFadeTask?.cancel()
        handoffFadeTask = nil
        preparedHandoffStream = nil
        handoffStandbyPlayer?.pause()
        handoffStandbyPlayer?.replaceCurrentItem(with: nil)
        handoffStandbyPlayer = nil
        handoffStandbyItem = nil
        activeOfflineLoaderDelegate?.invalidate()
        activeOfflineLoaderDelegate = nil
        isCurrentItemOffline = false
        halPlayTask?.cancel()
        halPlayTask = nil
        halSettingsReloadTask?.cancel()
        halSettingsReloadTask = nil
        halPlayer.stopAndRelease()
        clearHALState()
        loadTask?.cancel()
        loadTask = nil
        prefetchTask?.cancel()
        prefetchTask = nil
        queueContinuationTask?.cancel()
        queueContinuationTask = nil
        eqMixTask?.cancel()
        eqMixTask = nil
        volumePersistTask?.cancel()
        volumePersistTask = nil
        cleanupObservers()
        player.pause()
        player.replaceCurrentItem(with: nil)
    }

    private func applyEffectiveVolumes() {
        player.volume = volume * currentFadeGain
        outgoingPlayer?.volume = volume * outgoingFadeGain
        halPlayer.volume = volume
    }

    private func clearHALState() {
        isUsingHALForCurrentTrack = false
        isDirectHALActive = false
        isExclusiveHogActive = false
        isVolumeBypassedForBitPerfect = false
        activeOutputDeviceName = nil
        activeDeviceSampleRate = nil
        halStatusWarning = nil
    }

    private func applyHALMetadata(_ meta: CoreAudioHALPlayer.StreamMetadata, isActivePlayback: Bool) {
        isUsingHALForCurrentTrack = true
        isDirectHALActive = true
        isExclusiveHogActive = isActivePlayback && meta.deviceSession.hogModeAcquired
        isVolumeBypassedForBitPerfect = isActivePlayback && meta.deviceSession.hogModeAcquired && qualitySettings.bitPerfectFixedVolume
        activeOutputDeviceName = meta.deviceSession.deviceName
        activeDeviceSampleRate = meta.deviceSession.actualSampleRate
        halStatusWarning = meta.deviceSession.warningMessage

        let srcHz = Self.formatSampleRateKHz(meta.sourceSampleRate)
        let dacHz = Self.formatSampleRateKHz(meta.deviceSession.actualSampleRate)
        let modeBadge: String
        if meta.deviceSession.hogModeAcquired {
            modeBadge = meta.deviceSession.integerModeActive ? "Bit-Perfect Integer" : "Exclusive Hog"
        } else {
            modeBadge = "Direct HAL"
        }
        currentAudioFormatDetails = "\(meta.sourceBitDepth)-bit / \(srcHz) → ЦАП \(dacHz) · \(modeBadge)"
    }

    private static func formatSampleRateKHz(_ hz: Double) -> String {
        guard hz.isFinite && hz > 0 else { return "44.1 кГц" }
        let roundedHz = Int(hz.rounded())
        if roundedHz % 1000 == 0 {
            return "\(roundedHz / 1000) кГц"
        }
        return String(format: "%.1f кГц", hz / 1000.0)
    }

    private func cancelCrossfade(stopOutgoing: Bool = true) {
        crossfadeTimer?.invalidate()
        crossfadeTimer = nil
        isCrossfading = false
        crossfadeElapsedSeconds = 0.0
        crossfadeTotalDuration = 0.0
        crossfadeWaitSeconds = 0.0
        currentFadeGain = 1.0
        outgoingFadeGain = 0.0
        applyEffectiveVolumes()

        if stopOutgoing {
            if let outgoing = outgoingPlayer {
                outgoing.pause()
                outgoing.replaceCurrentItem(with: nil)
                outgoingPlayer = nil
            }
            outgoingOfflineLoaderDelegate?.invalidate()
            outgoingOfflineLoaderDelegate = nil
        }
    }

    private func syncNowPlayingQueue() {
        NowPlayingController.shared.updateQueueInfo(
            currentIndex: currentIndex,
            queueCount: queue.count,
            collectionIdentifier: currentCollectionIdentifier
        )
    }

    // MARK: - Queue & Playback Control

    public func setQueue(_ newQueue: [YMTrack], startingAt index: Int = 0, keepShuffle: Bool = false) {
        if isRemoteControlled {
            let syncTracks = newQueue.map { SyncTrackDTO(from: $0) }
            let clamped = newQueue.isEmpty ? 0 : max(0, min(index, newQueue.count - 1))
            onRemoteCommand?(.playTrackContext(tracks: syncTracks, startIndex: clamped, sourceTitle: nil))
            return
        }
        if newQueue.isEmpty {
            stopAndClear()
            return
        }
        guard checkSubscriptionEligibility() else { return }
        resetQueueContinuation()
        manuallyPinnedWaveCleanIds.removeAll()
        if !keepShuffle {
            self.isShuffleEnabled = false
            self.unshuffledQueue = [] // Не дублируем память, пока Shuffle не включен
        }
        self.queue = newQueue
        self.queueVersion &+= 1
        self.currentIndex = max(0, min(index, newQueue.count - 1))
        playTrack(at: self.currentIndex)
    }

    /// Replaces `queue` and `currentIndex` around the currently playing track without restarting playback,
    /// resetting `progressTracker`, or emitting skip telemetry.
    public func replaceQueuePreservingCurrentTrack(_ newQueue: [YMTrack], currentIndex: Int) {
        guard !isRemoteControlled, newQueue.indices.contains(currentIndex) else { return }
        resetQueueContinuation()
        self.queue = newQueue
        self.currentIndex = currentIndex
        self.hasPrefetchedNextTrack = false
        self.nextPreloadedStream = nil
        self.queueVersion &+= 1
        if isShuffleEnabled {
            self.unshuffledQueue = newQueue
        } else {
            self.unshuffledQueue = []
        }
        syncNowPlayingQueue()
        maybePrefetchQueueContinuation()
        onLocalStateChanged?()
    }

    /// Attaches an async pagination provider for the active non-wave queue (e.g. Favorites or Search),
    /// allowing seamless playback and hotkey/button skipping beyond the initial loaded batch (50+ tracks).
    public func attachQueueContinuation(_ provider: @escaping QueueContinuationProvider) {
        self.queueContinuationProvider = provider
        self.isFetchingQueueContinuation = false
        self.pendingContinuationAdvance = false
        maybePrefetchQueueContinuation()
    }

    private func resetQueueContinuation() {
        queueGeneration &+= 1
        queueContinuationTask?.cancel()
        queueContinuationTask = nil
        queueContinuationProvider = nil
        isFetchingQueueContinuation = false
        pendingContinuationAdvance = false
    }

    private func existingQueueTrackIds() -> Set<String> {
        var ids = Set<String>(minimumCapacity: queue.count * 2)
        for track in queue {
            ids.insert(track.id)
            if let colon = track.id.firstIndex(of: ":") {
                ids.insert(String(track.id[..<colon]))
            }
        }
        return ids
    }

    private func maybePrefetchQueueContinuation() {
        guard !isWaveMode,
              queueContinuationProvider != nil,
              !queue.isEmpty,
              queue.count - currentIndex <= 8 else { return }
        triggerQueueContinuation(advanceWhenReady: false)
    }

    private func triggerQueueContinuation(advanceWhenReady: Bool) {
        guard !isWaveMode, let provider = queueContinuationProvider else { return }
        if advanceWhenReady {
            pendingContinuationAdvance = true
        }
        guard !isFetchingQueueContinuation else { return }

        isFetchingQueueContinuation = true
        let generation = queueGeneration
        let existingIds = existingQueueTrackIds()

        queueContinuationTask = Task { @MainActor [weak self] in
            guard let self = self else { return }
            let fetched = await provider(existingIds)
            guard !Task.isCancelled, self.queueGeneration == generation else { return }

            self.isFetchingQueueContinuation = false
            self.queueContinuationTask = nil

            let currentIds = self.existingQueueTrackIds()
            let uniqueNew = fetched.filter { track in
                if track.isPlaceholder || track.isSpacer { return false }
                if currentIds.contains(track.id) { return false }
                if let colon = track.id.firstIndex(of: ":") {
                    return !currentIds.contains(String(track.id[..<colon]))
                }
                return true
            }

            guard !uniqueNew.isEmpty else {
                // Reached the end of the paginated source
                self.queueContinuationProvider = nil
                self.pendingContinuationAdvance = false
                return
            }

            let tracksToAppend = self.isShuffleEnabled ? uniqueNew.shuffled() : uniqueNew
            self.queue.append(contentsOf: tracksToAppend)
            if self.isShuffleEnabled {
                self.unshuffledQueue.append(contentsOf: uniqueNew)
            }
            self.syncNowPlayingQueue()

            let shouldAdvance = self.pendingContinuationAdvance
            self.pendingContinuationAdvance = false
            if shouldAdvance && self.currentIndex + 1 < self.queue.count {
                self.playTrack(at: self.currentIndex + 1)
            }
        }
    }

    public func assignQueue(_ newQueue: [YMTrack], startingAt index: Int = 0) {
        setQueue(newQueue, startingAt: index)
    }

    public func addToQueue(_ tracks: [YMTrack]) {
        appendToQueue(tracks)
    }

    public func insertNext(_ track: YMTrack) {
        let insertIndex = currentIndex + 1
        if insertIndex <= queue.count {
            self.queue.insert(track, at: insertIndex)
            if insertIndex == currentIndex + 1 {
                self.hasPrefetchedNextTrack = false
                self.nextPreloadedStream = nil
            }
            if !isWaveMode && isShuffleEnabled {
                self.unshuffledQueue.append(track)
            }
        syncNowPlayingQueue()
        } else {
            appendToQueue([track])
        }
    }

    public func removeFromQueue(at index: Int) {
        if isRemoteControlled {
            guard index >= 0 && index < queue.count else { return }
            onRemoteCommand?(.removeQueueIndex(remoteQueueWindowStart + index))
            return
        }
        guard index >= 0 && index < queue.count && index != currentIndex else { return }
        queue.remove(at: index)
        if index < currentIndex {
            currentIndex = max(0, currentIndex - 1)
        }
        if index == currentIndex + 1 {
            hasPrefetchedNextTrack = false
            nextPreloadedStream = nil
        }
        queueVersion &+= 1
        syncNowPlayingQueue()
        onLocalStateChanged?()
    }

    public func moveQueueItem(from fromIndex: Int, to toIndex: Int) {
        if isRemoteControlled {
            guard fromIndex >= 0 && fromIndex < queue.count,
                  toIndex >= 0 && toIndex < queue.count,
                  fromIndex != toIndex else { return }
            onRemoteCommand?(.moveQueueItem(from: remoteQueueWindowStart + fromIndex, to: remoteQueueWindowStart + toIndex))
            return
        }
        guard fromIndex >= 0 && fromIndex < queue.count,
              toIndex >= 0 && toIndex < queue.count,
              fromIndex != toIndex else { return }
        let item = queue.remove(at: fromIndex)
        queue.insert(item, at: toIndex)
        if currentIndex == fromIndex {
            currentIndex = toIndex
        } else if fromIndex < currentIndex && toIndex >= currentIndex {
            currentIndex -= 1
        } else if fromIndex > currentIndex && toIndex <= currentIndex {
            currentIndex += 1
        }
        hasPrefetchedNextTrack = false
        nextPreloadedStream = nil
        queueVersion &+= 1
        syncNowPlayingQueue()
        onLocalStateChanged?()
    }

    /// Injects user-selected tracks straight into the currently active wave right after any previously
    /// user-pinned upcoming tracks, dropping stale unpinned Rotor recommendations behind them while keeping
    /// current track playback uninterrupted and avoiding duplicates.
    @discardableResult
    public func injectTracksIntoActiveWave(_ rawTracks: [YMTrack]) -> [YMTrack] {
        guard isWaveMode else { return [] }

        let validInput = rawTracks.filter { !$0.isPlaceholder && !$0.isSpacer }
        guard !validInput.isEmpty else { return [] }

        let currentCleanId = currentTrack.map { OfflineTrackID.clean($0.id) }
        if currentIndex + 1 < queue.count {
            let upcomingCleanSet = Set(queue[(currentIndex + 1)...].map { OfflineTrackID.clean($0.id) })
            manuallyPinnedWaveCleanIds = manuallyPinnedWaveCleanIds.intersection(upcomingCleanSet)
        } else {
            manuallyPinnedWaveCleanIds.removeAll()
        }

        var seenBatch = Set<String>()
        var accepted: [YMTrack] = []
        var tracksToInsert: [YMTrack] = []
        for track in validInput {
            let cleanId = OfflineTrackID.clean(track.id)
            guard seenBatch.insert(cleanId).inserted else { continue }
            accepted.append(track)
            if cleanId == currentCleanId {
                continue
            }
            tracksToInsert.append(track)
        }

        if queue.isEmpty {
            if !tracksToInsert.isEmpty {
                for t in tracksToInsert {
                    manuallyPinnedWaveCleanIds.insert(OfflineTrackID.clean(t.id))
                }
                self.queue = tracksToInsert
                self.currentIndex = 0
                playTrack(at: 0)
            }
            return accepted
        }

        if !tracksToInsert.isEmpty {
            let insertCleanSet = Set(tracksToInsert.map { OfflineTrackID.clean($0.id) })
            var preservedPinned: [YMTrack] = []
            if currentIndex + 1 < queue.count {
                for upcoming in queue[(currentIndex + 1)...] {
                    let cleanId = OfflineTrackID.clean(upcoming.id)
                    if manuallyPinnedWaveCleanIds.contains(cleanId) && !insertCleanSet.contains(cleanId) {
                        preservedPinned.append(upcoming)
                    }
                }
            }

            let prefixEnd = min(currentIndex + 1, queue.count)
            let prefix = Array(queue[0..<prefixEnd])
            for t in tracksToInsert {
                manuallyPinnedWaveCleanIds.insert(OfflineTrackID.clean(t.id))
            }

            let hadPendingAdvance = pendingWaveAdvance
            pendingWaveAdvance = false
            self.queue = prefix + preservedPinned + tracksToInsert
            self.hasPrefetchedNextTrack = false
            self.nextPreloadedStream = nil
            syncNowPlayingQueue()

            if hadPendingAdvance && currentIndex + 1 < queue.count {
                playTrack(at: currentIndex + 1)
            }
        }

        return accepted
    }

    public func appendToQueue(_ tracks: [YMTrack]) {
        guard !tracks.isEmpty else { return }
        let wasWaitingForWaveAdvance = pendingWaveAdvance
        pendingWaveAdvance = false

        self.queue.append(contentsOf: tracks)
        self.queueVersion &+= 1
        if isWaveMode && currentIndex > 40 {
            // Очищаем прослушанные треки волны раньше (порог 40 вместо 100)
            let dropCount = currentIndex - 10
            if dropCount > 0 {
                self.queue.removeFirst(dropCount)
                self.currentIndex -= dropCount
            }
        } else if !isWaveMode && isShuffleEnabled {
            self.unshuffledQueue.append(contentsOf: tracks)
        }

        syncNowPlayingQueue()
        if !isRemoteControlled {
            onLocalStateChanged?()
        }

        if isWaveMode && wasWaitingForWaveAdvance && currentIndex + 1 < queue.count {
            playTrack(at: currentIndex + 1)
        }
    }

    public func playTrack(at index: Int) {
        if isRemoteControlled {
            guard index >= 0 && index < queue.count else { return }
            onRemoteCommand?(.playQueueIndex(remoteQueueWindowStart + index))
            return
        }
        guard checkSubscriptionEligibility() else { return }
        guard index >= 0 && index < queue.count else { return }
        cancelCrossfade(stopOutgoing: true)
        pendingWaveAdvance = false

        if timeObserverToken == nil {
            setupTimeObserver()
        }

        // If playing existing track, report skip event
        if let current = currentTrack, isPlaying {
            recordPlaybackSession()
            if !suppressNextSkipTelemetry {
                onTrackSkipped?(current, accumulatedPlayedSeconds)
                if isWaveMode {
                    onWaveTrackOutcome?(current, .skipped(playedSeconds: accumulatedPlayedSeconds))
                }
            }
        }
        suppressNextSkipTelemetry = false

        self.currentIndex = index
        let track = queue[index]
        manuallyPinnedWaveCleanIds.remove(OfflineTrackID.clean(track.id))
        self.currentTrack = track
        self.hasPrefetchedNextTrack = false
        self.currentStreamRetryCount = 0
        self.accumulatedPlayedSeconds = 0
        self.lastObservedPlaybackTime = 0
        self.lastPublishedProgressTime = 0
        self.trackStartTimestamp = Date()
        self.lastPlayActionAtMs = Int64(Date().timeIntervalSince1970 * 1000)
        self.progressTracker.reset()

        loadAndPlay(track: track, seekTo: nil, isInitialTrackStart: true)
        onLocalStateChanged?()

        // Check if queue needs more items from Rotor / Station or paginated non-wave source
        if isWaveMode && queue.count - currentIndex <= 2 {
            onQueueNeedsMoreTracks?()
        } else {
            maybePrefetchQueueContinuation()
        }
    }

    public func togglePlayPause() {
        if isRemoteControlled {
            onRemoteCommand?(.togglePlayPause())
            return
        }
        if isPlaying {
            pause()
        } else {
            play()
        }
    }

    public func play() {
        if isRemoteControlled {
            onRemoteCommand?(.play())
            return
        }
        guard checkSubscriptionEligibility() else { return }
        guard currentTrack != nil else { return }
        if isUsingHALForCurrentTrack {
            halPlayTask?.cancel()
            halPlayTask = Task { @MainActor [weak self] in
                guard let self, self.isUsingHALForCurrentTrack else { return }
                do {
                    try await self.halPlayer.play()
                    guard !Task.isCancelled, self.isUsingHALForCurrentTrack else { return }
                    if let meta = self.halPlayer.activeMetadata {
                        self.applyHALMetadata(meta, isActivePlayback: true)
                    }
                    self.trackStartTimestamp = Date()
                    self.lastPlayActionAtMs = Int64(Date().timeIntervalSince1970 * 1000)
                    self.isPlaying = true
                    NowPlayingController.shared.updatePlaybackState(isPlaying: true, currentTime: self.actualPlaybackTime)
                    self.onLocalStateChanged?()
                } catch {
                    guard !Task.isCancelled else { return }
                    print("[AudioEngine] HAL resume error: \(error)")
                    self.halStatusWarning = "Ошибка возобновления эксклюзивного вывода — переключено на стандартный плеер"
                    self.clearHALState()
                    self.reloadCurrentTrackStream(forceRefresh: false, forceAutoPlay: true)
                }
            }
            return
        }
        if timeObserverToken == nil {
            setupTimeObserver()
        }
        if !isPlaying {
            trackStartTimestamp = Date()
        }
        lastPlayActionAtMs = Int64(Date().timeIntervalSince1970 * 1000)
        player.play()
        if isCrossfading {
            outgoingPlayer?.play()
        }
        isPlaying = true
        if let currentItem = player.currentItem,
           player.timeControlStatus == .waitingToPlayAtSpecifiedRate {
            scheduleStallRecoveryIfNeeded(for: currentItem)
        }
        NowPlayingController.shared.updatePlaybackState(isPlaying: true, currentTime: actualPlaybackTime)
        onLocalStateChanged?()
    }

    public func pause() {
        if isRemoteControlled {
            onRemoteCommand?(.pause())
            return
        }
        stallMonitorTask?.cancel()
        stallMonitorTask = nil
        recordPlaybackSession() // Fix: Record played seconds BEFORE setting isPlaying = false!
        halPlayTask?.cancel()
        halPlayTask = nil
        if isUsingHALForCurrentTrack {
            halPlayer.pause()
            isExclusiveHogActive = false
            isVolumeBypassedForBitPerfect = false
            isPlaying = false
            NowPlayingController.shared.updatePlaybackState(isPlaying: false, currentTime: actualPlaybackTime)
            onLocalStateChanged?()
            return
        }
        player.pause()
        if isCrossfading {
            outgoingPlayer?.pause()
        }
        isPlaying = false
        NowPlayingController.shared.updatePlaybackState(isPlaying: false, currentTime: actualPlaybackTime)
        onLocalStateChanged?()
    }

    public func stopAndClear() {
        cancelCrossfade(stopOutgoing: true)
        handoffFadeTask?.cancel()
        handoffFadeTask = nil
        preparedHandoffStream = nil
        handoffStandbyPlayer?.pause()
        handoffStandbyPlayer?.replaceCurrentItem(with: nil)
        handoffStandbyPlayer = nil
        handoffStandbyItem = nil
        activeOfflineLoaderDelegate?.invalidate()
        activeOfflineLoaderDelegate = nil
        isCurrentItemOffline = false
        halPlayTask?.cancel()
        halPlayTask = nil
        halSettingsReloadTask?.cancel()
        halSettingsReloadTask = nil
        halPlayer.stopAndRelease()
        clearHALState()
        loadTask?.cancel()
        loadTask = nil
        prefetchTask?.cancel()
        prefetchTask = nil
        eqMixTask?.cancel()
        eqMixTask = nil
        detachItemObservers()
        player.pause()
        player.replaceCurrentItem(with: nil)
        isPlaying = false
        isLoading = false
        isRemoteControlled = false
        currentTrack = nil
        queue = []
        queueVersion &+= 1
        currentIndex = 0
        isWaveMode = false
        isShuffleEnabled = false
        repeatMode = .off
        unshuffledQueue = []
        activeWaveContext = .myWaveDefault
        activeWaveVibe = .defaultWave
        suppressNextSkipTelemetry = false
        pendingWaveAdvance = false
        manuallyPinnedWaveCleanIds.removeAll()
        resetQueueContinuation()
        currentStreamInfo = nil
        availableStreamInfos = []
        currentAudioFormatDetails = nil
        nextPreloadedStream = nil
        remoteOutputInfo = nil
        remoteQueueWindowStart = 0
        remoteTotalQueueCount = 0
        progressTracker.reset()
        NowPlayingController.shared.clearNowPlaying()
    }

    public func next() {
        if isRemoteControlled {
            onRemoteCommand?(.next())
            return
        }
        if currentIndex + 1 < queue.count {
            pendingWaveAdvance = false
            pendingContinuationAdvance = false
            playTrack(at: currentIndex + 1)
        } else if isWaveMode {
            pendingWaveAdvance = true
            onQueueNeedsMoreTracks?()
        } else if queueContinuationProvider != nil {
            triggerQueueContinuation(advanceWhenReady: true)
        } else if repeatMode == .all && !queue.isEmpty {
            playTrack(at: 0)
        }
    }

    public func previous() {
        if isRemoteControlled {
            onRemoteCommand?(.previous())
            return
        }
        // If track played for > 3 seconds, restart current track
        if actualPlaybackTime > 3.0 {
            seek(to: 0)
        } else if currentIndex > 0 {
            playTrack(at: currentIndex - 1)
        } else if currentIndex == 0 && currentTrack != nil {
            seek(to: 0)
        }
    }

    /// Relative seek in seconds (+5 or -5 seconds).
    public func seekRelative(by seconds: Double) {
        let current = actualPlaybackTime
        let dur = progressTracker.duration
        let target = min(max(current + seconds, 0.0), dur > 0 ? dur : max(0.0, current + seconds))
        seek(to: target)
    }

    public func seek(to seconds: Double) {
        guard seconds.isFinite && seconds >= 0 else { return }
        if isRemoteControlled {
            let clamped = max(0, seconds)
            progressTracker.currentTime = clamped
            onRemoteCommand?(.seek(positionMs: Int64(clamped * 1000)))
            return
        }
        cancelCrossfade(stopOutgoing: true)
        progressTracker.currentTime = seconds
        progressTracker.seekLockUntil = Date().addingTimeInterval(0.4)
        lastObservedPlaybackTime = seconds
        lastPublishedProgressTime = seconds
        if isUsingHALForCurrentTrack {
            halPlayer.seek(to: seconds)
            progressTracker.seekLockUntil = .distantPast
            NowPlayingController.shared.updatePlaybackPosition(seconds: seconds, isPlaying: isPlaying)
            onLocalStateChanged?()
            return
        }
        let cmTime = CMTime(seconds: seconds, preferredTimescale: 600)
        player.seek(to: cmTime, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] completed in
            Task { @MainActor [weak self] in
                guard let self = self, completed else { return }
                self.progressTracker.currentTime = seconds
                self.progressTracker.seekLockUntil = .distantPast
                self.lastObservedPlaybackTime = seconds
                self.lastPublishedProgressTime = seconds
                NowPlayingController.shared.updatePlaybackPosition(seconds: seconds, isPlaying: self.isPlaying)
                self.onLocalStateChanged?()
            }
        }
    }

    public func setRepeatMode(_ mode: FlowSyncRepeatMode) {
        if isRemoteControlled {
            onRemoteCommand?(.setRepeat(mode))
            return
        }
        self.repeatMode = mode
        onLocalStateChanged?()
    }

    // MARK: - Shuffle Controls

    public func toggleShuffle() {
        if isRemoteControlled {
            onRemoteCommand?(.toggleShuffle())
            return
        }
        if isWaveMode {
            isShuffleEnabled = false
            return
        }

        if isShuffleEnabled {
            // Turning shuffle OFF
            isShuffleEnabled = false
            if !unshuffledQueue.isEmpty {
                self.queue = unshuffledQueue
                if let current = currentTrack, let newIndex = queue.firstIndex(where: { $0.id == current.id }) {
                    self.currentIndex = newIndex
                }
                self.hasPrefetchedNextTrack = false
                self.nextPreloadedStream = nil
            }
        } else {
            // Turning shuffle ON
            isShuffleEnabled = true
            unshuffledQueue = queue
            guard !queue.isEmpty else { return }

            if currentIndex >= 0 && currentIndex < queue.count {
                var others = queue
                let current = others.remove(at: currentIndex)
                self.queue = [current] + others.shuffled()
                self.currentIndex = 0
            } else if let current = currentTrack {
                let others = queue.filter { $0.id != current.id }
                self.queue = [current] + others.shuffled()
                self.currentIndex = 0
            } else {
                self.queue = queue.shuffled()
                self.currentIndex = 0
            }
            self.hasPrefetchedNextTrack = false
            self.nextPreloadedStream = nil
        }
        self.queueVersion &+= 1
        syncNowPlayingQueue()
        onLocalStateChanged?()
    }

    public func playShuffled(_ tracks: [YMTrack]) {
        guard checkSubscriptionEligibility() else { return }
        let filtered = tracks.filter { !$0.isPlaceholder && !$0.isSpacer }
        guard !filtered.isEmpty else { return }
        self.unshuffledQueue = filtered
        let shuffled = filtered.shuffled()
        self.isShuffleEnabled = true
        self.isWaveMode = false
        setQueue(shuffled, startingAt: 0, keepShuffle: true)
    }

    // MARK: - Wave Queue Trimming & Facades

    public func trimUpcomingWaveQueue(keepNextCount: Int = 1) {
        guard isWaveMode, !queue.isEmpty else { return }
        let maxIndex = min(queue.count - 1, currentIndex + max(0, keepNextCount))
        if maxIndex < queue.count - 1 {
            queue = Array(queue.prefix(maxIndex + 1))
            hasPrefetchedNextTrack = false
            nextPreloadedStream = nil
            syncNowPlayingQueue()
        }
        onQueueNeedsMoreTracks?()
    }

    public func startWave(forTrack track: YMTrack) {
        let context = YMWaveContext.forTrack(track)
        if isRemoteControlled {
            onRemoteCommand?(.startWave(context: WaveContextDTO(from: context), vibe: activeWaveVibe.rawValue))
            return
        }
        guard checkSubscriptionEligibility() else { return }
        onStartCustomWaveRequested?(context, nil)
    }

    public func startWave(forPlaylist playlist: YMPlaylist, tracks: [YMTrack]) {
        let sampleIds = tracks.filter { !$0.isPlaceholder && !$0.isSpacer }.shuffled().prefix(5).map(\.id)
        let context = YMWaveContext.forPlaylist(playlist, sampleTrackIds: Array(sampleIds))
        if isRemoteControlled {
            onRemoteCommand?(.startWave(context: WaveContextDTO(from: context), vibe: activeWaveVibe.rawValue))
            return
        }
        guard checkSubscriptionEligibility() else { return }
        onStartCustomWaveRequested?(context, nil)
    }

    public func startWave(forArtist artist: YMArtist) {
        let context = YMWaveContext.forArtist(artist)
        if isRemoteControlled {
            onRemoteCommand?(.startWave(context: WaveContextDTO(from: context), vibe: activeWaveVibe.rawValue))
            return
        }
        guard checkSubscriptionEligibility() else { return }
        onStartCustomWaveRequested?(context, nil)
    }

    public func applyWaveTuning(_ signal: YMWaveTuningSignal, for targetTrack: YMTrack? = nil) {
        if isRemoteControlled {
            let signalDTO: WaveTuningSignalDTO
            switch signal {
            case .moreLikeThis: signalDTO = .moreLikeThis
            case .lessLikeThis: signalDTO = .lessLikeThis
            case .moreDiversity: signalDTO = .moreDiversity
            }
            onRemoteCommand?(.waveTuning(signalDTO))
            return
        }
        guard isWaveMode, let track = targetTrack ?? currentTrack else { return }
        switch signal {
        case .moreLikeThis:
            onWaveTrackOutcome?(track, .moreLikeThis)
            self.trimUpcomingWaveQueue(keepNextCount: 1)
            Task {
                try? await RotorService.shared.sendAlgorithmicMoreLikeThis(track: track)
            }
        case .lessLikeThis:
            onWaveTrackOutcome?(track, .lessLikeThis)
            let isCurrent = (track.id == currentTrack?.id)
            let played = isCurrent ? actualPlaybackTime : 0
            if isCurrent {
                self.suppressNextSkipTelemetry = true
                self.trimUpcomingWaveQueue(keepNextCount: 2)
                self.next()
            } else {
                self.trimUpcomingWaveQueue(keepNextCount: 1)
            }
            Task {
                try? await RotorService.shared.sendAlgorithmicLessLikeThis(track: track, playedSeconds: played)
            }
        case .moreDiversity:
            let newVibe: YMWaveVibePreset = (activeWaveVibe == .unfamiliar) ? .defaultWave : .unfamiliar
            onStartCustomWaveRequested?(activeWaveContext, newVibe)
        }
    }

    // MARK: - Stream Loading & Expired Token Recovery

    /// Never allow direct CoreAudioHALPlayer (AUHAL) for Bluetooth or AirPlay outputs.
    public nonisolated static func shouldUseHAL(
        settingsUseHAL: Bool,
        resolvedTransport: AudioTransportKind?
    ) -> Bool {
        guard settingsUseHAL else { return false }
        if let transport = resolvedTransport, transport == .bluetooth || transport == .airPlay {
            return false
        }
        return true
    }

    private var effectiveUseHAL: Bool {
        let transport = CoreAudioDeviceManager.shared.resolveDevice(preferredUID: qualitySettings.audioOutputDeviceUID)?.transport
        return Self.shouldUseHAL(settingsUseHAL: qualitySettings.usesDirectHALBackend, resolvedTransport: transport)
    }

    private func loadAndPlay(track: YMTrack, seekTo seekSeconds: Double?, autoPlay: Bool = true, forceRefresh: Bool = false, isInitialTrackStart: Bool = true) {
        guard checkSubscriptionEligibility() else { return }
        loadTask?.cancel()
        halPlayTask?.cancel()
        halPlayTask = nil
        NavigationCoordinator.shared.lyricsTrack = nil
        if timeObserverToken == nil {
            setupTimeObserver()
        }
        self.isLoading = true
        let initialDuration = Double(track.durationMs ?? 0) / 1000.0
        self.progressTracker.update(currentTime: seekSeconds ?? 0, duration: initialDuration)
        TrackAIMetadataStore.shared.ensureLoaded(trackId: track.id, priority: .high)

        let useHAL = effectiveUseHAL
        if !useHAL {
            halPlayer.stopAndRelease()
            clearHALState()
        }

        loadTask = Task { [weak self] in
            guard let self = self else { return }

            let cleanTrackId = OfflineTrackID.clean(track.id)
            if !forceRefresh,
               let uid = AuthService.shared.currentUser?.userId ?? KeychainManager.shared.getUserId(),
               let offlineRecord = await OfflineStorageStore.shared.record(for: cleanTrackId, ownerUid: uid) {
                let fileURL = await OfflineStorageStore.shared.audioFileURL(for: offlineRecord)
                if FileManager.default.fileExists(atPath: fileURL.path) {
                    if useHAL {
                        guard !Task.isCancelled, self.currentTrack?.id == track.id else { return }
                        let syntheticInfo = YMDownloadInfo(
                            codec: offlineRecord.codec,
                            bitrateInKbps: offlineRecord.bitrateInKbps,
                            downloadInfoUrl: fileURL,
                            direct: true,
                            lossless: offlineRecord.isLossless
                        )
                        self.currentStreamInfo = syntheticInfo
                        self.availableStreamInfos = [syntheticInfo]
                        await self.startHALPlayback(
                            track: track,
                            seekTo: seekSeconds,
                            autoPlay: autoPlay,
                            isInitialTrackStart: isInitialTrackStart,
                            offlineRecord: offlineRecord,
                            resolvedStream: nil
                        )
                        return
                    }

                    if let built = OfflineAssetResourceLoaderDelegate.makeAsset(
                        fileURL: fileURL,
                        trackId: offlineRecord.id,
                        codec: offlineRecord.codec,
                        key: OfflineCrypto.audioKey
                    ) {
                        guard !Task.isCancelled, self.currentTrack?.id == track.id else {
                            built.delegate.invalidate()
                            return
                        }
                        let syntheticInfo = YMDownloadInfo(
                            codec: offlineRecord.codec,
                            bitrateInKbps: offlineRecord.bitrateInKbps,
                            downloadInfoUrl: built.asset.url,
                            direct: true,
                            lossless: offlineRecord.isLossless
                        )
                        self.currentStreamInfo = syntheticInfo
                        self.availableStreamInfos = [syntheticInfo]
                        self.attachPreparedAsset(
                            built.asset,
                            offlineDelegate: built.delegate,
                            for: track,
                            seekTo: seekSeconds,
                            autoPlay: autoPlay,
                            isInitialTrackStart: isInitialTrackStart
                        )
                        return
                    }
                }
            }

            var resolvedStream: YMNetworkClient.YMResolvedAudioStream?

            // Check if stream was already pre-fetched
            if !forceRefresh, let preloaded = self.nextPreloadedStream, preloaded.trackId == track.id, Date().timeIntervalSince(preloaded.fetchedAt) < 120 {
                resolvedStream = preloaded.stream
                self.nextPreloadedStream = nil
            } else {
                let retryDelaysNs: [UInt64] = [600_000_000, 1_500_000_000]
                var attempt = 0
                while true {
                    do {
                        resolvedStream = try await self.streamResolver(
                            track.id,
                            self.qualitySettings.preset,
                            self.qualitySettings.codecPreference,
                            forceRefresh || attempt > 0
                        )
                        break
                    } catch is CancellationError {
                        return
                    } catch let apiError as YMAPIError {
                        if case .unauthorized = apiError {
                            print("[AudioEngine] Unauthorized resolving stream for track \(track.id)")
                            break
                        }
                        print("[AudioEngine] Error resolving stream URL for track \(track.id) (attempt \(attempt + 1)): \(apiError)")
                        if attempt < retryDelaysNs.count, !Task.isCancelled, self.currentTrack?.id == track.id {
                            let delayNs = retryDelaysNs[attempt]
                            attempt += 1
                            try? await Task.sleep(nanoseconds: delayNs)
                            guard !Task.isCancelled, self.currentTrack?.id == track.id else { return }
                            continue
                        }
                        break
                    } catch {
                        print("[AudioEngine] Error resolving stream URL for track \(track.id) (attempt \(attempt + 1)): \(error)")
                        if attempt < retryDelaysNs.count, !Task.isCancelled, self.currentTrack?.id == track.id {
                            let delayNs = retryDelaysNs[attempt]
                            attempt += 1
                            try? await Task.sleep(nanoseconds: delayNs)
                            guard !Task.isCancelled, self.currentTrack?.id == track.id else { return }
                            continue
                        }
                        break
                    }
                }
            }

            guard !Task.isCancelled, self.currentTrack?.id == track.id else { return }

            guard let stream = resolvedStream else {
                self.halPlayer.stopAndRelease()
                self.clearHALState()
                self.isLoading = false
                self.isPlaying = false
                self.cancelCrossfade(stopOutgoing: true)
                NowPlayingController.shared.updatePlaybackState(isPlaying: false, currentTime: self.actualPlaybackTime)
                self.onLocalStateChanged?()
                return
            }

            self.currentStreamInfo = stream.downloadInfo
            self.availableStreamInfos = stream.allAvailableInfos

            if useHAL {
                await self.startHALPlayback(
                    track: track,
                    seekTo: seekSeconds,
                    autoPlay: autoPlay,
                    isInitialTrackStart: isInitialTrackStart,
                    offlineRecord: nil,
                    resolvedStream: stream
                )
            } else {
                self.attachPlayerItem(with: stream.url, for: track, seekTo: seekSeconds, autoPlay: autoPlay, isInitialTrackStart: isInitialTrackStart)
            }
        }
    }

    private func startHALPlayback(
        track: YMTrack,
        seekTo seekSeconds: Double?,
        autoPlay: Bool,
        isInitialTrackStart: Bool,
        offlineRecord: OfflineTrackRecord?,
        resolvedStream: YMNetworkClient.YMResolvedAudioStream?
    ) async {
        cancelCrossfade(stopOutgoing: true)
        detachItemObservers()
        player.pause()
        player.replaceCurrentItem(with: nil)
        activeOfflineLoaderDelegate?.invalidate()
        activeOfflineLoaderDelegate = nil
        isCurrentItemOffline = (offlineRecord != nil)

        halPlayTask?.cancel()
        halPlayTask = nil
        halPlayer.stopAndRelease()
        clearHALState()
        currentAudioFormatDetails = nil
        currentStreamFetchedAt = Date()

        do {
            let source: AudioByteDataSource
            let codec: String

            if let record = offlineRecord {
                let fileURL = await OfflineStorageStore.shared.audioFileURL(for: record)
                guard FileManager.default.fileExists(atPath: fileURL.path) else {
                    throw NSError(domain: "com.flow.hal", code: -2, userInfo: [
                        NSLocalizedDescriptionKey: "Оффлайн файл трека не найден."
                    ])
                }
                source = try OfflineEncryptedAudioDataSource(
                    fileURL: fileURL,
                    trackId: record.id,
                    codec: record.codec,
                    key: OfflineCrypto.audioKey
                )
                codec = record.codec
            } else if let stream = resolvedStream {
                source = try await ProgressiveHTTPAudioDataSource.open(url: stream.url, codec: stream.downloadInfo.codec)
                codec = stream.downloadInfo.codec
            } else {
                throw YMAPIError.emptyResult
            }

            guard !Task.isCancelled, self.currentTrack?.id == track.id else {
                source.close()
                return
            }

            halPlayer.volume = self.volume
            let meta = try await halPlayer.loadAndStart(
                source: source,
                codec: codec,
                seekTo: seekSeconds,
                autoPlay: autoPlay,
                preferredDeviceUID: qualitySettings.audioOutputDeviceUID,
                switchSampleRate: qualitySettings.autoSampleRateSwitching,
                requestHogMode: qualitySettings.exclusiveHogMode,
                bypassVolume: qualitySettings.bitPerfectFixedVolume
            )

            guard !Task.isCancelled, self.currentTrack?.id == track.id else {
                halPlayer.stopAndRelease()
                clearHALState()
                return
            }

            applyHALMetadata(meta, isActivePlayback: autoPlay)
            let validDur = meta.durationSeconds > 0 ? meta.durationSeconds : (Double(track.durationMs ?? 0) / 1000.0)
            let initialPos = max(0.0, seekSeconds ?? 0.0)
            progressTracker.update(currentTime: initialPos, duration: validDur)
            lastObservedPlaybackTime = initialPos
            lastPublishedProgressTime = initialPos

            if autoPlay {
                self.isPlaying = true
                self.trackStartTimestamp = Date()
            } else {
                self.isPlaying = false
            }
            self.isLoading = false
            notifyTrackStartedMetadata(
                track,
                seekSeconds: initialPos,
                autoPlay: autoPlay,
                isInitialTrackStart: isInitialTrackStart
            )
        } catch {
            if error is CancellationError || Task.isCancelled || self.currentTrack?.id != track.id {
                return
            }
            if let apiErr = error as? YMAPIError, case .streamExpired = apiErr {
                print("[AudioEngine] HAL stream expired (401/403). Retrying stream resolution...")
                halPlayer.stopAndRelease()
                clearHALState()
                handleStreamFailure()
                return
            }

            print("[AudioEngine] CoreAudio HAL failed (\(error)). Falling back to AVPlayer...")
            halPlayer.stopAndRelease()
            clearHALState()
            let fallbackMsg = "Ошибка эксклюзивного вывода (\(error.localizedDescription)) — переключено на стандартный плеер"

            if let record = offlineRecord {
                let fileURL = await OfflineStorageStore.shared.audioFileURL(for: record)
                if FileManager.default.fileExists(atPath: fileURL.path),
                   let built = OfflineAssetResourceLoaderDelegate.makeAsset(
                       fileURL: fileURL,
                       trackId: record.id,
                       codec: record.codec,
                       key: OfflineCrypto.audioKey
                   ) {
                    self.halStatusWarning = fallbackMsg
                    let syntheticInfo = YMDownloadInfo(
                        codec: record.codec,
                        bitrateInKbps: record.bitrateInKbps,
                        downloadInfoUrl: built.asset.url,
                        direct: true,
                        lossless: record.isLossless
                    )
                    self.currentStreamInfo = syntheticInfo
                    self.availableStreamInfos = [syntheticInfo]
                    self.attachPreparedAsset(
                        built.asset,
                        offlineDelegate: built.delegate,
                        for: track,
                        seekTo: seekSeconds,
                        autoPlay: autoPlay,
                        isInitialTrackStart: isInitialTrackStart
                    )
                    return
                }
            }

            if let stream = resolvedStream {
                self.halStatusWarning = fallbackMsg
                self.attachPlayerItem(
                    with: stream.url,
                    for: track,
                    seekTo: seekSeconds,
                    autoPlay: autoPlay,
                    isInitialTrackStart: isInitialTrackStart
                )
            } else {
                self.halStatusWarning = fallbackMsg
                self.isLoading = false
                self.isPlaying = false
            }
        }
    }

    private func notifyTrackStartedMetadata(
        _ track: YMTrack,
        seekSeconds: Double,
        autoPlay: Bool,
        isInitialTrackStart: Bool
    ) {
        if isInitialTrackStart {
            NowPlayingController.shared.updateTrack(
                track,
                isPlaying: autoPlay,
                currentTime: seekSeconds,
                queueIndex: currentIndex,
                queueCount: queue.count,
                collectionIdentifier: currentCollectionIdentifier
            )
            RemoteCommandManager.shared.updateLikeState(isLiked: LikesService.shared.isLiked(trackId: track.id))
            onTrackStarted?(track)
            if isWaveMode {
                onWaveTrackOutcome?(track, .started)
            }
            if !isRemoteControlled {
                onLocalStateChanged?()
            }
        } else {
            NowPlayingController.shared.updatePlaybackPosition(currentTime: seekSeconds, isPlaying: autoPlay)
        }
    }

    private func attachPlayerItem(
        with url: URL,
        for track: YMTrack,
        seekTo seekSeconds: Double?,
        autoPlay: Bool = true,
        isInitialTrackStart: Bool = true,
        fadeInDurationMs: Int? = nil
    ) {
        var assetOptions: [String: Any] = [:]
        if let codec = currentStreamInfo?.codec.lowercased() {
            if codec == "flac" {
                assetOptions["AVURLAssetOutOfBandMIMETypeKey"] = "audio/flac"
            } else if codec.contains("mp4") || codec == "aac" || codec == "he-aac" {
                assetOptions["AVURLAssetOutOfBandMIMETypeKey"] = "audio/mp4"
            }
        }

        let asset = AVURLAsset(url: url, options: assetOptions.isEmpty ? nil : assetOptions)
        attachPreparedAsset(
            asset,
            offlineDelegate: nil,
            for: track,
            seekTo: seekSeconds,
            autoPlay: autoPlay,
            isInitialTrackStart: isInitialTrackStart,
            fadeInDurationMs: fadeInDurationMs
        )
    }

    private func attachPreparedAsset(
        _ asset: AVURLAsset,
        offlineDelegate: OfflineAssetResourceLoaderDelegate?,
        for track: YMTrack,
        seekTo seekSeconds: Double?,
        autoPlay: Bool = true,
        isInitialTrackStart: Bool = true,
        fadeInDurationMs: Int? = nil
    ) {
        detachItemObservers()
        if let previousDelegate = activeOfflineLoaderDelegate, previousDelegate !== offlineDelegate {
            previousDelegate.invalidate()
        }
        activeOfflineLoaderDelegate = offlineDelegate
        isCurrentItemOffline = (offlineDelegate != nil)

        self.currentAudioFormatDetails = nil
        self.currentStreamFetchedAt = Date()
        self.failedItemsHandled.removeAll()

        let item = AVPlayerItem(asset: asset)

        self.updateAudioFormatDetails(for: item)

        // Observe end, failure, error-log and playback-stalled notifications
        self.itemEndObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime,
            object: item,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.handleTrackDidFinish()
            }
        }

        self.itemFailedObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemFailedToPlayToEndTime,
            object: item,
            queue: .main
        ) { [weak self, weak item] _ in
            MainActor.assumeIsolated {
                self?.handleStreamFailure(for: item)
            }
        }

        self.itemStatusObserver = item.observe(\.status, options: [.new]) { [weak self, weak item] observedItem, _ in
            MainActor.assumeIsolated {
                if observedItem.status == .failed {
                    print("[AudioEngine] AVPlayerItem status failed: \(String(describing: observedItem.error))")
                    self?.handleStreamFailure(for: item)
                }
            }
        }

        self.itemErrorLogObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemNewErrorLogEntry,
            object: item,
            queue: .main
        ) { [weak self, weak item] _ in
            MainActor.assumeIsolated {
                guard let self, let item else { return }
                if let code = item.errorLog()?.events.last?.errorStatusCode {
                    let criticalCodes: Set<Int> = [401, 403, 404, 410, -1001, -1005, -1100]
                    if criticalCodes.contains(code) && (self.player.timeControlStatus != .playing || Date().timeIntervalSince(self.currentStreamFetchedAt) > 60) {
                        self.handleStreamFailure(for: item)
                    }
                }
            }
        }

        self.itemStalledObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemPlaybackStalled,
            object: item,
            queue: .main
        ) { [weak self, weak item] _ in
            MainActor.assumeIsolated {
                guard let self, let item else { return }
                if Date().timeIntervalSince(self.currentStreamFetchedAt) > 120 {
                    self.handleStreamFailure(for: item)
                } else {
                    self.scheduleStallRecoveryIfNeeded(for: item)
                }
            }
        }

        self.timeControlStatusObserver = player.observe(\.timeControlStatus, options: [.initial, .new]) { [weak self, weak item] observedPlayer, _ in
            MainActor.assumeIsolated {
                guard let self, let item, self.player.currentItem === item else { return }
                if observedPlayer.timeControlStatus == .waitingToPlayAtSpecifiedRate &&
                    (self.isPlaying || observedPlayer.rate > 0) &&
                    !self.isCurrentItemOffline {
                    self.scheduleStallRecoveryIfNeeded(for: item)
                } else {
                    self.stallMonitorTask?.cancel()
                    self.stallMonitorTask = nil
                }
            }
        }

        player.replaceCurrentItem(with: item)

        eqMixTask?.cancel()
        eqMixTask = nil
        if EqualizerSettings.shared.isEnabled {
            eqMixTask = Task { [weak self, weak item] in
                guard let self = self, let item = item else { return }
                if let mix = await AudioEqualizerTapBuilder.makeAudioMix(for: asset) {
                    guard !Task.isCancelled, EqualizerSettings.shared.isEnabled, self.player.currentItem === item else { return }
                    item.audioMix = mix
                }
            }
        }

        if let seekSeconds = seekSeconds, seekSeconds > 0 {
            let cmTime = CMTime(seconds: seekSeconds, preferredTimescale: 600)
            player.seek(to: cmTime, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self, weak item] _ in
                MainActor.assumeIsolated {
                    guard let self = self, let item = item, self.player.currentItem === item else { return }
                    if autoPlay {
                        if let fadeMs = fadeInDurationMs, fadeMs > 0 {
                            self.startPlaybackWithMicroFadeIn(durationMs: fadeMs)
                        } else {
                            self.player.play()
                        }
                        self.isPlaying = true
                        self.trackStartTimestamp = Date()
                        if self.player.timeControlStatus == .waitingToPlayAtSpecifiedRate {
                            self.scheduleStallRecoveryIfNeeded(for: item)
                        }
                    } else {
                        self.isPlaying = false
                    }
                    self.isLoading = false
                    self.notifyTrackStartedMetadata(
                        track,
                        seekSeconds: seekSeconds,
                        autoPlay: autoPlay,
                        isInitialTrackStart: isInitialTrackStart
                    )
                }
            }
        } else {
            if autoPlay {
                if let fadeMs = fadeInDurationMs, fadeMs > 0 {
                    startPlaybackWithMicroFadeIn(durationMs: fadeMs)
                } else {
                    player.play()
                }
                isPlaying = true
                trackStartTimestamp = Date()
                if player.timeControlStatus == .waitingToPlayAtSpecifiedRate {
                    scheduleStallRecoveryIfNeeded(for: item)
                }
            } else {
                isPlaying = false
            }
            isLoading = false
            notifyTrackStartedMetadata(
                track,
                seekSeconds: 0,
                autoPlay: autoPlay,
                isInitialTrackStart: isInitialTrackStart
            )
        }
    }

    private func updateAudioFormatDetails(for item: AVPlayerItem) {
        let asset = item.asset
        Task { [weak self] in
            do {
                let tracks: [AVAssetTrack]
                if #available(macOS 13.0, *) {
                    tracks = try await asset.loadTracks(withMediaType: .audio)
                } else {
                    tracks = asset.tracks(withMediaType: .audio)
                }
                guard let audioTrack = tracks.first else { return }

                let descriptions: [Any]
                if #available(macOS 13.0, *) {
                    descriptions = try await audioTrack.load(.formatDescriptions)
                } else {
                    descriptions = audioTrack.formatDescriptions
                }

                if let desc = descriptions.first {
                    let typeRef = desc as CFTypeRef
                    if CFGetTypeID(typeRef) == CMFormatDescriptionGetTypeID() {
                        let formatDesc = desc as! CMFormatDescription
                        if CMFormatDescriptionGetMediaType(formatDesc) == kCMMediaType_Audio {
                            let basic = CMAudioFormatDescriptionGetStreamBasicDescription(formatDesc)
                            if let asbd = basic?.pointee {
                                let sampleRate = Int(asbd.mSampleRate)
                                let channels = asbd.mChannelsPerFrame
                                let channelStr = channels == 2 ? "Stereo" : (channels == 1 ? "Mono" : "\(channels) ch")
                                await MainActor.run { [weak self] in
                                    guard let self = self, self.player.currentItem === item else { return }
                                    self.currentAudioFormatDetails = "\(sampleRate) Hz, \(channelStr)"
                                }
                            }
                        }
                    }
                }
            } catch {
                // Ignore load errors for remote streams that haven't buffered headers yet
            }
        }
    }

    private func handleTrackDidFinish() {
        guard !isRemoteControlled, let track = currentTrack else { return }
        recordPlaybackSession()
        onTrackFinished?(track, accumulatedPlayedSeconds)
        if isWaveMode {
            onWaveTrackOutcome?(track, .finished(playedSeconds: accumulatedPlayedSeconds))
        }
        if repeatMode == .one && !isWaveMode {
            accumulatedPlayedSeconds = 0
            trackStartTimestamp = Date()
            seek(to: 0)
            play()
            return
        }
        suppressNextSkipTelemetry = true
        next()
    }

    private func handleStreamFailure(for failedItem: AVPlayerItem? = nil) {
        if let failedItem {
            guard self.player.currentItem === failedItem else { return }
            let id = ObjectIdentifier(failedItem)
            if failedItemsHandled.contains(id) { return }
            failedItemsHandled.insert(id)
        }
        guard let track = currentTrack, currentStreamRetryCount < maxStreamRetries else {
            print("[AudioEngine] Max stream retry count reached or no current track.")
            isLoading = false
            isPlaying = false
            onLocalStateChanged?()
            return
        }

        if isCurrentItemOffline {
            isCurrentItemOffline = false
            activeOfflineLoaderDelegate?.invalidate()
            activeOfflineLoaderDelegate = nil
            cancelCrossfade(stopOutgoing: true)
            currentStreamRetryCount += 1
            let interruptedPosition = actualPlaybackTime
            print("[AudioEngine] Offline stream failed at \(interruptedPosition)s. Falling back to online stream...")
            loadAndPlay(track: track, seekTo: interruptedPosition, autoPlay: true, forceRefresh: true, isInitialTrackStart: false)
            return
        }

        cancelCrossfade(stopOutgoing: true)
        currentStreamRetryCount += 1
        let interruptedPosition = actualPlaybackTime
        print("[AudioEngine] Stream failed at \(interruptedPosition)s. Retrying sign & seek (attempt \(currentStreamRetryCount))...")

        let isFlacMp4 = currentStreamInfo?.codec.lowercased().contains("flac-mp4") == true
        let shouldFallbackToMp3 = isFlacMp4 || currentStreamRetryCount >= 2

        self.nextPreloadedStream = nil
        self.loadTask?.cancel()
        self.isLoading = true

        loadTask = Task { [weak self] in
            guard let self = self else { return }
            do {
                let codecPref: YMAudioCodecPreference = shouldFallbackToMp3 ? .mp3 : self.qualitySettings.codecPreference
                let resolved = try await self.streamResolver(
                    track.id,
                    shouldFallbackToMp3 ? .high320 : self.qualitySettings.preset,
                    codecPref,
                    true
                )
                guard !Task.isCancelled, self.currentTrack?.id == track.id else { return }
                self.currentStreamInfo = resolved.downloadInfo
                self.availableStreamInfos = resolved.allAvailableInfos
                if self.effectiveUseHAL && self.currentStreamRetryCount < 2 {
                    await self.startHALPlayback(
                        track: track,
                        seekTo: interruptedPosition,
                        autoPlay: true,
                        isInitialTrackStart: false,
                        offlineRecord: nil,
                        resolvedStream: resolved
                    )
                } else {
                    self.halPlayer.stopAndRelease()
                    self.clearHALState()
                    self.attachPlayerItem(with: resolved.url, for: track, seekTo: interruptedPosition, autoPlay: true, isInitialTrackStart: false)
                }
            } catch {
                print("[AudioEngine] Error during stream recovery: \(error)")
                self.isLoading = false
                self.isPlaying = false
                self.onLocalStateChanged?()
            }
        }
    }

    private func scheduleStallRecoveryIfNeeded(for item: AVPlayerItem) {
        guard !isCurrentItemOffline, !isUsingHALForCurrentTrack else { return }
        guard stallMonitorTask == nil else { return }
        stallMonitorTask = Task { @MainActor [weak self, weak item] in
            try? await Task.sleep(for: .seconds(7))
            guard let self, let item, !Task.isCancelled else { return }
            self.stallMonitorTask = nil
            guard self.isPlaying,
                  self.player.currentItem === item,
                  self.player.timeControlStatus == .waitingToPlayAtSpecifiedRate else {
                return
            }
            print("[AudioEngine] Playback stalled in waitingToPlayAtSpecifiedRate for >7s, triggering recovery")
            self.handleStreamFailure(for: item)
        }
    }

    // MARK: - Periodic Time & Preload Observer

    private var isHostWindowVisible: Bool {
        guard let app = NSApp, !app.isHidden else { return false }
        guard let window = app.keyWindow ?? app.mainWindow ?? app.windows.first(where: { $0.isVisible && !$0.isMiniaturized }) else {
            return false
        }
        return !window.isMiniaturized && window.occlusionState.contains(.visible)
    }

    private func setupTimeObserver() {
        let interval = CMTime(seconds: 0.25, preferredTimescale: 600)
        timeObserverToken = player.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self] time in
            MainActor.assumeIsolated {
                guard let self = self, self.isPlaying, !self.isUsingHALForCurrentTrack else { return }

                let currentTime = CMTimeGetSeconds(time)
                guard !currentTime.isNaN && !currentTime.isInfinite else { return }

                let duration = self.player.currentItem?.duration.seconds ?? 0
                let validDuration = (!duration.isNaN && !duration.isInfinite && duration > 0) ? duration : (Double(self.currentTrack?.durationMs ?? 0) / 1000.0)
                let readyToReset = currentTime > 5.0 && self.player.timeControlStatus == .playing
                self.handlePeriodicTimeUpdate(
                    currentTime: currentTime,
                    duration: validDuration,
                    allowCrossfade: true,
                    isReadyToResetRetries: readyToReset
                )
            }
        }
    }

    private func handlePeriodicTimeUpdate(
        currentTime: Double,
        duration: Double,
        allowCrossfade: Bool,
        isReadyToResetRetries: Bool
    ) {
        let validDuration = (duration.isFinite && duration > 0) ? duration : (Double(currentTrack?.durationMs ?? 0) / 1000.0)

        lastObservedPlaybackTime = currentTime

        if currentStreamRetryCount > 0 && isReadyToResetRetries {
            currentStreamRetryCount = 0
        }

        if let trackId = currentTrack?.id, (lastSyncedDurationTrackId != trackId || abs(lastSyncedDuration - validDuration) >= 0.5) {
            lastSyncedDurationTrackId = trackId
            lastSyncedDuration = validDuration
            NowPlayingController.shared.updateDuration(validDuration)
        }

        // UI Progress Tracker: publish only when the host window is visible and active
        if isHostWindowVisible {
            let isLyricsPresented = NavigationCoordinator.shared.isLyricsPresented
            if isLyricsPresented || abs(currentTime - lastPublishedProgressTime) >= 0.35 {
                progressTracker.update(currentTime: currentTime, duration: validDuration)
                lastPublishedProgressTime = currentTime
            }
        }

        let remaining = validDuration - currentTime
        let crossfadeSec = qualitySettings.crossfadeDuration
        let prefetchLeadTime = max(15.0, crossfadeSec + 6.0)

        // Pre-load next track well ahead of crossfade/track end
        if validDuration > prefetchLeadTime && remaining <= prefetchLeadTime && !hasPrefetchedNextTrack {
            triggerNextTrackPrefetch()
        }

        // Trigger dual-player equal-power crossfade only on standard AVPlayer path (disabled in Direct HAL / Hog Mode)
        if allowCrossfade &&
           !isUsingHALForCurrentTrack &&
           crossfadeSec >= 0.5,
           !isCrossfading,
           validDuration > crossfadeSec + 2.0,
           remaining <= crossfadeSec,
           remaining > 0.25,
           currentIndex + 1 < queue.count {
            beginCrossfadeToNextTrack(duration: min(crossfadeSec, remaining))
        }
    }

    private func beginCrossfadeToNextTrack(duration: Double) {
        guard checkSubscriptionEligibility() else { return }
        guard !isCrossfading, currentIndex + 1 < queue.count, duration >= 0.25 else { return }

        // Report completion telemetry for the outgoing track
        if let finishingTrack = currentTrack {
            recordPlaybackSession()
            onTrackFinished?(finishingTrack, accumulatedPlayedSeconds)
            if isWaveMode {
                onWaveTrackOutcome?(finishingTrack, .finished(playedSeconds: accumulatedPlayedSeconds))
            }
        }

        // Release any previous outgoing player before swapping
        if let staleOutgoing = outgoingPlayer {
            staleOutgoing.pause()
            staleOutgoing.replaceCurrentItem(with: nil)
            outgoingPlayer = nil
        }
        outgoingOfflineLoaderDelegate?.invalidate()
        outgoingOfflineLoaderDelegate = activeOfflineLoaderDelegate
        activeOfflineLoaderDelegate = nil
        isCurrentItemOffline = false

        // Detach observers and time observer from the outgoing player WITHOUT cancelling its remaining buffer
        if let token = timeObserverToken {
            player.removeTimeObserver(token)
            timeObserverToken = nil
        }
        detachItemObservers(cancelAssetLoading: false)

        // Move active player to outgoingPlayer and create a fresh AVPlayer for the incoming track
        outgoingPlayer = player
        player = AVPlayer()

        isCrossfading = true
        currentFadeGain = 0.0
        outgoingFadeGain = 1.0
        crossfadeElapsedSeconds = 0.0
        crossfadeTotalDuration = duration
        crossfadeWaitSeconds = 0.0
        lastPublishedProgressTime = 0
        applyEffectiveVolumes()
        setupTimeObserver()

        // Advance queue to the incoming track
        pendingWaveAdvance = false
        suppressNextSkipTelemetry = false
        currentIndex += 1
        let nextTrack = queue[currentIndex]
        currentTrack = nextTrack
        hasPrefetchedNextTrack = false
        currentStreamRetryCount = 0
        accumulatedPlayedSeconds = 0
        lastObservedPlaybackTime = 0
        trackStartTimestamp = Date()
        progressTracker.reset()

        loadAndPlay(track: nextTrack, seekTo: nil, autoPlay: true, isInitialTrackStart: true)
        if !isRemoteControlled {
            onLocalStateChanged?()
        }

        if isWaveMode && queue.count - currentIndex <= 2 {
            onQueueNeedsMoreTracks?()
        } else {
            maybePrefetchQueueContinuation()
        }

        // Start 20 Hz equal-power crossfade timer (0.05s step) in .common RunLoop mode
        crossfadeTimer?.invalidate()
        let timer = Timer(timeInterval: 0.05, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self = self, self.isCrossfading else { return }
                guard self.isPlaying else { return }

                let incomingReady = !self.isLoading && self.player.timeControlStatus == .playing
                if !incomingReady && self.crossfadeWaitSeconds < 3.0 {
                    self.crossfadeWaitSeconds += 0.05
                    self.outgoingFadeGain = 1.0
                    self.currentFadeGain = 0.0
                    self.applyEffectiveVolumes()
                    if let outgoing = self.outgoingPlayer, outgoing.timeControlStatus != .playing && outgoing.currentItem?.status != .readyToPlay {
                        self.cancelCrossfade(stopOutgoing: true)
                    }
                    return
                }

                self.crossfadeElapsedSeconds += 0.05
                let progress = min(1.0, self.crossfadeElapsedSeconds / max(0.05, self.crossfadeTotalDuration))
                let angle = Float(progress * Double.pi * 0.5)
                self.currentFadeGain = sin(angle)
                self.outgoingFadeGain = cos(angle)
                self.applyEffectiveVolumes()

                if progress >= 1.0 {
                    self.cancelCrossfade(stopOutgoing: true)
                }
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        crossfadeTimer = timer
    }

    private func triggerNextTrackPrefetch() {
        guard !hasPrefetchedNextTrack else { return }
        hasPrefetchedNextTrack = true

        let nextIndex = currentIndex + 1
        guard nextIndex < queue.count else {
            if isWaveMode {
                onQueueNeedsMoreTracks?()
            }
            return
        }

        let nextTrack = queue[nextIndex]
        if OfflineDownloadManager.shared.isDownloaded(trackId: nextTrack.id) {
            return
        }
        prefetchTask?.cancel()
        let preset = qualitySettings.preset
        let codec = qualitySettings.codecPreference

        prefetchTask = Task { [weak self] in
            do {
                let resolved = try await YMNetworkClient.shared.resolveAudioStream(
                    for: nextTrack.id,
                    preset: preset,
                    codecPreference: codec
                )
                guard !Task.isCancelled else { return }
                await MainActor.run { [weak self] in
                    self?.nextPreloadedStream = (trackId: nextTrack.id, stream: resolved, fetchedAt: Date())
                }
            } catch {
                print("[AudioEngine] Background prefetch failed for next track \(nextTrack.id): \(error)")
            }
        }
    }

    // MARK: - Audio Quality Controls

    public func setAudioQualityPreset(_ preset: YMAudioQualityPreset) {
        guard qualitySettings.preset != preset else { return }
        qualitySettings.setPreset(preset)
        reloadCurrentTrackStream()
    }

    public func setCodecPreference(_ pref: YMAudioCodecPreference) {
        guard qualitySettings.codecPreference != pref else { return }
        qualitySettings.setCodecPreference(pref)
        reloadCurrentTrackStream()
    }

    public func selectStreamVariant(_ info: YMDownloadInfo) {
        guard let track = currentTrack else { return }
        cancelCrossfade(stopOutgoing: true)
        self.nextPreloadedStream = nil
        let interruptedPosition = actualPlaybackTime
        let wasPlaying = self.isPlaying
        self.isLoading = true
        loadTask?.cancel()

        loadTask = Task { [weak self] in
            guard let self = self else { return }
            do {
                let resolved = try await YMNetworkClient.shared.resolveAudioStream(
                    for: track.id,
                    specificInfo: info,
                    forceRefresh: false
                )
                guard !Task.isCancelled, self.currentTrack?.id == track.id else { return }
                self.currentStreamInfo = resolved.downloadInfo
                self.availableStreamInfos = resolved.allAvailableInfos
                if self.effectiveUseHAL {
                    await self.startHALPlayback(
                        track: track,
                        seekTo: interruptedPosition,
                        autoPlay: wasPlaying,
                        isInitialTrackStart: false,
                        offlineRecord: nil,
                        resolvedStream: resolved
                    )
                } else {
                    self.halPlayer.stopAndRelease()
                    self.clearHALState()
                    self.attachPlayerItem(with: resolved.url, for: track, seekTo: interruptedPosition, autoPlay: wasPlaying, isInitialTrackStart: false)
                }
            } catch {
                print("[AudioEngine] Error switching to stream variant \(info.displayDescription): \(error)")
                self.isLoading = false
            }
        }
    }

    public func reloadCurrentTrackStream(forceRefresh: Bool = false, forceAutoPlay: Bool? = nil) {
        guard let track = currentTrack else { return }
        cancelCrossfade(stopOutgoing: true)
        self.nextPreloadedStream = nil
        let currentPos = actualPlaybackTime
        let wasPlaying = forceAutoPlay ?? self.isPlaying
        loadAndPlay(track: track, seekTo: currentPos, autoPlay: wasPlaying, forceRefresh: forceRefresh, isInitialTrackStart: false)
    }

    private func recordPlaybackSession() {
        if isPlaying {
            let sessionPlayed = Date().timeIntervalSince(trackStartTimestamp)
            accumulatedPlayedSeconds += sessionPlayed
        }
    }

    // MARK: - System Lifecycle & Audio Route Integration

    private func setupHALCallbacks() {
        halPlayer.onTimeUpdate = { [weak self] time, dur in
            guard let self, self.isUsingHALForCurrentTrack, self.isPlaying else { return }
            self.handlePeriodicTimeUpdate(
                currentTime: time,
                duration: dur,
                allowCrossfade: false,
                isReadyToResetRetries: time > 5.0
            )
        }

        halPlayer.onTrackFinished = { [weak self] in
            guard let self, self.isUsingHALForCurrentTrack else { return }
            self.isPlaying = false
            self.isExclusiveHogActive = false
            self.isVolumeBypassedForBitPerfect = false
            self.handleTrackDidFinish()
        }

        halPlayer.onPlaybackError = { [weak self] error in
            guard let self, self.isUsingHALForCurrentTrack else { return }
            if let apiErr = error as? YMAPIError, case .streamExpired = apiErr {
                self.clearHALState()
                self.handleStreamFailure()
                return
            }

            let track = self.currentTrack
            let interruptedPos = self.actualPlaybackTime
            self.clearHALState()
            self.halStatusWarning = "Ошибка эксклюзивного вывода (\(error.localizedDescription)) — переключено на стандартный плеер"

            guard let track else {
                self.isPlaying = false
                self.isLoading = false
                return
            }

            self.isLoading = true
            self.loadTask?.cancel()
            self.loadTask = Task { [weak self] in
                guard let self else { return }
                do {
                    let resolved = try await YMNetworkClient.shared.resolveAudioStream(
                        for: track.id,
                        preset: self.qualitySettings.preset,
                        codecPreference: self.qualitySettings.codecPreference,
                        forceRefresh: false
                    )
                    guard !Task.isCancelled, self.currentTrack?.id == track.id else { return }
                    self.currentStreamInfo = resolved.downloadInfo
                    self.availableStreamInfos = resolved.allAvailableInfos
                    self.attachPlayerItem(
                        with: resolved.url,
                        for: track,
                        seekTo: interruptedPos,
                        autoPlay: true,
                        isInitialTrackStart: false
                    )
                } catch {
                    self.isLoading = false
                    self.isPlaying = false
                }
            }
        }

        CoreAudioDeviceManager.shared.onActiveDeviceDisconnected = { [weak self] disconnectedID in
            guard let self, self.isUsingHALForCurrentTrack else { return }
            if self.halPlayer.activeMetadata?.deviceSession.deviceID == disconnectedID || self.activeOutputDeviceName != nil {
                if self.isPlaying {
                    self.pause()
                } else {
                    self.halPlayer.stopAndRelease()
                }
                self.isDirectHALActive = false
                self.isExclusiveHogActive = false
                self.isVolumeBypassedForBitPerfect = false
                self.halStatusWarning = "Аудиоустройство отключено — воспроизведение приостановлено"
            }
        }

        CoreAudioDeviceManager.shared.onDefaultOutputDeviceChanged = { [weak self] in
            guard let self,
                  self.qualitySettings.audioOutputDeviceUID.isEmpty,
                  self.isUsingHALForCurrentTrack,
                  self.currentTrack != nil else { return }
            self.halSettingsReloadTask?.cancel()
            self.halSettingsReloadTask = Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 180_000_000)
                guard let self, !Task.isCancelled else { return }
                self.reloadCurrentTrackStream(forceRefresh: false, forceAutoPlay: self.isPlaying)
            }
        }
    }

    private func setupSystemObservers() {
        // macOS Sleep / Wake notifications
        sleepObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.willSleepNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self = self, !self.isRemoteControlled else { return }
                self.sleepTimestamp = Date()
                self.wasPlayingBeforeSleep = self.isPlaying
                if self.isPlaying {
                    self.pause()
                }
            }
        }

        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self = self, !self.isRemoteControlled else { return }
                if self.wasPlayingBeforeSleep {
                    let sleepDuration = self.sleepTimestamp.map { Date().timeIntervalSince($0) } ?? 0
                    if sleepDuration > 120 && self.currentTrack != nil && !self.isCurrentItemOffline {
                        self.reloadCurrentTrackStream(forceRefresh: true, forceAutoPlay: true)
                    } else {
                        self.play()
                    }
                }
            }
        }

        let center = NotificationCenter.default
        let occlusionObs = center.addObserver(
            forName: NSWindow.didChangeOcclusionStateNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.resyncPlaybackProgressIfNeeded()
            }
        }
        let deminiaturizeObs = center.addObserver(
            forName: NSWindow.didDeminiaturizeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.resyncPlaybackProgressIfNeeded()
            }
        }
        let unhideObs = center.addObserver(
            forName: NSApplication.didUnhideNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.resyncPlaybackProgressIfNeeded()
            }
        }
        let eqObs = center.addObserver(
            forName: .ymEqualizerEnabledDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.handleEqualizerEnabledChange()
            }
        }
        let halSettingsObs = center.addObserver(
            forName: .ymAudioOutputSettingsDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.currentTrack != nil else { return }
                self.halSettingsReloadTask?.cancel()
                self.halSettingsReloadTask = Task { @MainActor [weak self] in
                    try? await Task.sleep(nanoseconds: 120_000_000)
                    guard let self, !Task.isCancelled, self.currentTrack != nil else { return }
                    self.reloadCurrentTrackStream(forceRefresh: false, forceAutoPlay: self.isPlaying)
                }
            }
        }
        appObservers = [occlusionObs, deminiaturizeObs, unhideObs, eqObs, halSettingsObs]
    }

    private func resyncPlaybackProgressIfNeeded() {
        guard isPlaying, isHostWindowVisible else { return }
        if isUsingHALForCurrentTrack {
            let currentTime = halPlayer.currentTime
            let validDuration = halPlayer.duration > 0 ? halPlayer.duration : (Double(currentTrack?.durationMs ?? 0) / 1000.0)
            guard currentTime.isFinite && currentTime >= 0 else { return }
            progressTracker.update(currentTime: currentTime, duration: validDuration)
            lastPublishedProgressTime = currentTime
            return
        }
        guard let currentItem = player.currentItem else { return }
        let currentTime = CMTimeGetSeconds(player.currentTime())
        guard !currentTime.isNaN && !currentTime.isInfinite else { return }
        let duration = currentItem.duration.seconds
        let validDuration = (!duration.isNaN && !duration.isInfinite && duration > 0) ? duration : (Double(currentTrack?.durationMs ?? 0) / 1000.0)
        progressTracker.update(currentTime: currentTime, duration: validDuration)
        lastPublishedProgressTime = currentTime
    }

    private func handleEqualizerEnabledChange() {
        guard let currentItem = player.currentItem else { return }
        eqMixTask?.cancel()
        eqMixTask = nil
        if EqualizerSettings.shared.isEnabled {
            if currentItem.audioMix == nil {
                let asset = currentItem.asset
                eqMixTask = Task { [weak self, weak currentItem] in
                    guard let self = self, let currentItem = currentItem else { return }
                    if let mix = await AudioEqualizerTapBuilder.makeAudioMix(for: asset) {
                        guard !Task.isCancelled, EqualizerSettings.shared.isEnabled, self.player.currentItem === currentItem else { return }
                        currentItem.audioMix = mix
                    }
                }
            }
        } else {
            currentItem.audioMix = nil
        }
    }

    private func detachItemObservers(cancelAssetLoading: Bool = true) {
        if cancelAssetLoading {
            player.currentItem?.cancelPendingSeeks()
            player.currentItem?.asset.cancelLoading()
        }
        stallMonitorTask?.cancel()
        stallMonitorTask = nil
        timeControlStatusObserver?.invalidate()
        timeControlStatusObserver = nil
        itemStatusObserver?.invalidate()
        itemStatusObserver = nil
        if let endObs = itemEndObserver {
            NotificationCenter.default.removeObserver(endObs)
            itemEndObserver = nil
        }
        if let failObs = itemFailedObserver {
            NotificationCenter.default.removeObserver(failObs)
            itemFailedObserver = nil
        }
        if let errObs = itemErrorLogObserver {
            NotificationCenter.default.removeObserver(errObs)
            itemErrorLogObserver = nil
        }
        if let stallObs = itemStalledObserver {
            NotificationCenter.default.removeObserver(stallObs)
            itemStalledObserver = nil
        }
    }

    // MARK: - FlowSync v1 Handoff, Micro-Fade & Remote Controller Support

    /// Pre-resolves stream URL/cache and pre-buffers AVPlayerItem for an incoming `handoff_prepare` without disturbing active playback.
    public func prepareForHandoff(track: YMTrack, positionSeconds: Double) async throws -> PreparedHandoffStream {
        let resolved = try await streamResolver(
            track.id,
            qualitySettings.preset,
            qualitySettings.codecPreference,
            false
        )
        let clampedPos = max(0, positionSeconds)
        let prepared = PreparedHandoffStream(
            track: track,
            resolvedStream: resolved,
            positionSeconds: clampedPos
        )
        self.preparedHandoffStream = prepared

        // Pre-buffer AVPlayerItem on an offscreen muted AVPlayer while peer is still playing
        var assetOptions: [String: Any] = [:]
        let codec = resolved.downloadInfo.codec.lowercased()
        if codec == "flac" {
            assetOptions["AVURLAssetOutOfBandMIMETypeKey"] = "audio/flac"
        } else if codec.contains("mp4") || codec == "aac" || codec == "he-aac" {
            assetOptions["AVURLAssetOutOfBandMIMETypeKey"] = "audio/mp4"
        }
        let asset = AVURLAsset(url: resolved.url, options: assetOptions.isEmpty ? nil : assetOptions)
        let standbyItem = AVPlayerItem(asset: asset)
        let standby = handoffStandbyPlayer ?? AVPlayer()
        standby.isMuted = true
        standby.volume = 0
        standby.pause()
        standby.replaceCurrentItem(with: standbyItem)
        if clampedPos > 0 {
            await standby.seek(to: CMTime(seconds: clampedPos, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
        }
        // Give AVFoundation up to 800ms to buffer headers & frames at clampedPos
        for _ in 0..<16 {
            if Task.isCancelled || standbyItem.status != .unknown { break }
            try? await Task.sleep(for: .milliseconds(50))
        }
        if standbyItem.status == .readyToPlay {
            handoffStandbyPlayer = standby
            handoffStandbyItem = standbyItem
        } else {
            standby.replaceCurrentItem(with: nil)
            handoffStandbyItem = nil
        }

        return prepared
    }

    public func discardPreparedHandoff() {
        preparedHandoffStream = nil
        handoffStandbyPlayer?.pause()
        handoffStandbyPlayer?.replaceCurrentItem(with: nil)
        handoffStandbyItem = nil
    }

    /// Commits an incoming handoff on Mac using a 150 ms micro-fade-in (never inter-track crossfade).
    public func commitPreparedHandoff(
        snapshot: PlaybackStateSnapshot,
        exactPositionSeconds: Double,
        shouldPlay: Bool,
        fadeInDurationMs: Int = 150
    ) async {
        cancelCrossfade(stopOutgoing: true)
        loadTask?.cancel()
        prefetchTask?.cancel()
        handoffFadeTask?.cancel()
        halPlayTask?.cancel()
        halSettingsReloadTask?.cancel()

        self.isRemoteControlled = false
        self.remoteOutputInfo = nil
        if timeObserverToken == nil {
            setupTimeObserver()
        }
        self.repeatMode = snapshot.repeatMode
        self.isShuffleEnabled = snapshot.isShuffled
        self.isWaveMode = snapshot.rotorState?.isWaveActive ?? false
        if let rotor = snapshot.rotorState {
            self.activeWaveContext = rotor.context.toYMWaveContext()
            self.activeWaveVibe = YMWaveVibePreset(rawValue: rotor.vibe) ?? .defaultWave
        }
        self.isSuppressingVolumeSideEffects = true
        self.volume = max(0, min(1, snapshot.volume))
        self.isSuppressingVolumeSideEffects = false
        applyEffectiveVolumes()

        if let window = snapshot.queueWindow, !window.isEmpty {
            self.queue = window.map { $0.toYMTrack() }
            let relativeIndex = snapshot.currentQueueIndex - snapshot.queueWindowStart
            self.currentIndex = max(0, min(relativeIndex, self.queue.count - 1))
            self.queueVersion &+= 1
        } else if let trackDto = snapshot.currentTrack {
            let ymTrack = trackDto.toYMTrack()
            if self.queue.isEmpty {
                self.queue = [ymTrack]
                self.currentIndex = 0
                self.queueVersion &+= 1
            } else if let foundIdx = self.queue.firstIndex(where: { OfflineTrackID.clean($0.id) == OfflineTrackID.clean(ymTrack.id) }) {
                self.currentIndex = foundIdx
            } else {
                self.queue = [ymTrack]
                self.currentIndex = 0
                self.queueVersion &+= 1
            }
        }

        self.remoteQueueWindowStart = 0
        self.remoteTotalQueueCount = self.queue.count

        guard let track = snapshot.currentTrack?.toYMTrack() ?? (self.queue.indices.contains(self.currentIndex) ? self.queue[self.currentIndex] : nil) else {
            self.currentTrack = nil
            self.isPlaying = false
            self.isLoading = false
            self.progressTracker.reset()
            return
        }

        self.currentTrack = track
        self.hasPrefetchedNextTrack = false
        self.currentStreamRetryCount = 0
        self.accumulatedPlayedSeconds = 0
        self.lastObservedPlaybackTime = exactPositionSeconds
        self.lastPublishedProgressTime = exactPositionSeconds
        self.trackStartTimestamp = Date()
        if shouldPlay {
            self.lastPlayActionAtMs = Int64(Date().timeIntervalSince1970 * 1000)
        }

        let durationSeconds = Double(snapshot.durationMs > 0 ? snapshot.durationMs : Int64(track.durationMs ?? 0)) / 1000.0
        self.progressTracker.update(currentTime: exactPositionSeconds, duration: durationSeconds)

        var resolvedStream: YMNetworkClient.YMResolvedAudioStream?
        var preparedPos: Double? = nil
        if let prepared = self.preparedHandoffStream, prepared.track.id == track.id {
            resolvedStream = prepared.resolvedStream
            preparedPos = prepared.positionSeconds
            self.preparedHandoffStream = nil
        } else {
            self.preparedHandoffStream = nil
            resolvedStream = try? await streamResolver(
                track.id,
                qualitySettings.preset,
                qualitySettings.codecPreference,
                false
            )
        }

        let readyStandbyItem = (handoffStandbyItem?.status == .readyToPlay && resolvedStream != nil) ? handoffStandbyItem : nil
        handoffStandbyPlayer?.pause()
        handoffStandbyPlayer?.replaceCurrentItem(with: nil)
        handoffStandbyItem = nil

        guard let stream = resolvedStream else {
            self.halPlayer.stopAndRelease()
            self.clearHALState()
            self.isLoading = false
            self.isPlaying = false
            return
        }

        self.currentStreamInfo = stream.downloadInfo
        self.availableStreamInfos = stream.allAvailableInfos

        // Stop any prior HAL session before starting handoff stream
        self.halPlayer.stopAndRelease()
        self.clearHALState()
        if let prebufferedAsset = readyStandbyItem?.asset as? AVURLAsset {
            let needsSeek = preparedPos.map { abs($0 - exactPositionSeconds) > 0.45 } ?? true
            self.attachPreparedAsset(
                prebufferedAsset,
                offlineDelegate: nil,
                for: track,
                seekTo: needsSeek ? exactPositionSeconds : (preparedPos ?? exactPositionSeconds),
                autoPlay: shouldPlay,
                isInitialTrackStart: true,
                fadeInDurationMs: shouldPlay ? fadeInDurationMs : nil
            )
        } else {
            self.attachPlayerItem(
                with: stream.url,
                for: track,
                seekTo: exactPositionSeconds,
                autoPlay: shouldPlay,
                isInitialTrackStart: true,
                fadeInDurationMs: shouldPlay ? fadeInDurationMs : nil
            )
        }

        if self.isWaveMode && (self.queue.count - 1 - self.currentIndex) <= 2 {
            self.onQueueNeedsMoreTracks?()
        } else {
            self.maybePrefetchQueueContinuation()
        }
    }

    /// Fades out active playback over 150 ms, pauses local player, releases CoreAudio HAL / Hog Mode,
    /// and switches engine to `isRemoteControlled = true`.
    public func fadeOutAndPauseForHandoff(durationMs: Int = 150) async {
        // Set remote-controlled flag immediately so no skip/finish telemetry fires during fade/pause.
        self.isRemoteControlled = true
        self.cancelCrossfade(stopOutgoing: true)
        self.loadTask?.cancel()
        self.prefetchTask?.cancel()
        self.handoffFadeTask?.cancel()
        self.halPlayTask?.cancel()
        self.halSettingsReloadTask?.cancel()
        self.preparedHandoffStream = nil

        if isPlaying && durationMs > 0 {
            let steps = 6
            let stepDuration = Duration.milliseconds(max(10, durationMs / steps))
            let startVol = self.volume
            for step in 1...steps {
                try? await Task.sleep(for: stepDuration)
                let factor = Float(steps - step) / Float(steps)
                if isUsingHALForCurrentTrack {
                    halPlayer.volume = startVol * factor
                } else {
                    player.volume = startVol * factor
                }
            }
            self.lastAppliedMicroFadeMs = durationMs
        }

        if isUsingHALForCurrentTrack {
            halPlayer.stopAndRelease()
            clearHALState()
        } else {
            detachItemObservers()
            player.pause()
            player.replaceCurrentItem(with: nil)
            player.volume = volume
        }
        isPlaying = false
        isLoading = false
        recordPlaybackSession()
        NowPlayingController.shared.updatePlaybackState(isPlaying: false, currentTime: actualPlaybackTime)

        // Audio Drain / AVDTP_SUSPEND settle so coreaudiod stops A2DP streaming before BT teardown
        try? await Task.sleep(for: .milliseconds(400))
    }

    /// Transitions engine into Remote Controller mode (e.g. on reconnect Last Active Play Wins)
    /// and releases any exclusive CoreAudio HAL / Hog Mode capture.
    public func setRemoteControlled(_ remoteControlled: Bool) {
        self.isRemoteControlled = remoteControlled
        if remoteControlled {
            cancelCrossfade(stopOutgoing: true)
            loadTask?.cancel()
            prefetchTask?.cancel()
            handoffFadeTask?.cancel()
            halPlayTask?.cancel()
            halSettingsReloadTask?.cancel()
            halPlayer.stopAndRelease()
            clearHALState()
            player.pause()
            isPlaying = false
            isLoading = false
        } else {
            remoteOutputInfo = nil
            isVolumeBypassedForBitPerfect = false
            remoteQueueWindowStart = 0
        }
    }

    /// Updates observable UI state from a remote owner's `PlaybackStateSnapshot` without local playback.
    public func applyRemoteSnapshot(
        _ snapshot: PlaybackStateSnapshot,
        interpolatedPositionSeconds: Double,
        preserveSeekPosition: Bool = false,
        preserveVolume: Bool = false
    ) {
        self.isRemoteControlled = true
        self.isPlaying = snapshot.isPlaying
        self.isLoading = snapshot.isBuffering
        self.repeatMode = snapshot.repeatMode
        self.isShuffleEnabled = snapshot.isShuffled
        if !preserveVolume {
            self.isSuppressingVolumeSideEffects = true
            self.volume = max(0, min(1, snapshot.volume))
            self.isSuppressingVolumeSideEffects = false
        }
        self.isVolumeBypassedForBitPerfect = snapshot.isVolumeFixed
        self.remoteOutputInfo = snapshot.audioOutputInfo
        self.isWaveMode = snapshot.rotorState?.isWaveActive ?? false
        if let rotor = snapshot.rotorState {
            self.activeWaveContext = rotor.context.toYMWaveContext()
            self.activeWaveVibe = YMWaveVibePreset(rawValue: rotor.vibe) ?? .defaultWave
        }
        self.remoteTotalQueueCount = snapshot.totalQueueCount

        if let window = snapshot.queueWindow {
            self.queue = window.map { $0.toYMTrack() }
            self.remoteQueueWindowStart = snapshot.queueWindowStart
            self.queueVersion = snapshot.queueVersion
        } else if let current = snapshot.currentTrack?.toYMTrack() {
            if self.queue.isEmpty {
                self.queue = [current]
                self.remoteQueueWindowStart = snapshot.currentQueueIndex
            }
        }

        if !self.queue.isEmpty {
            let localIdx = snapshot.currentQueueIndex - self.remoteQueueWindowStart
            if localIdx >= 0 && localIdx < self.queue.count {
                self.currentIndex = localIdx
            } else if let current = snapshot.currentTrack?.toYMTrack(),
                      let matched = self.queue.firstIndex(where: { OfflineTrackID.clean($0.id) == OfflineTrackID.clean(current.id) }) {
                self.currentIndex = matched
            }
        } else {
            self.currentIndex = 0
        }

        self.currentTrack = snapshot.currentTrack?.toYMTrack()

        let durationSeconds = Double(max(0, snapshot.durationMs)) / 1000.0
        if !preserveSeekPosition {
            self.progressTracker.update(currentTime: max(0, interpolatedPositionSeconds), duration: durationSeconds)
        } else if durationSeconds > 0 {
            self.progressTracker.duration = durationSeconds
        }
    }

    /// Builds a protocol-compliant `PlaybackStateSnapshot` from the current local Mac playback state.
    public func buildPlaybackSnapshot(
        ownerId: String,
        likedTrackIds: Set<String> = [],
        rotorState: RotorSyncDTO? = nil,
        includeQueueWindow: Bool = true,
        queueWindowBack: Int = FlowSyncConstants.queueWindowBack,
        queueWindowAhead: Int = FlowSyncConstants.queueWindowAhead
    ) -> PlaybackStateSnapshot {
        let slice = FlowSyncQueueWindow.slice(
            queue: queue,
            currentIndex: currentIndex,
            back: queueWindowBack,
            ahead: queueWindowAhead,
            includeWindow: includeQueueWindow,
            likedTrackIds: likedTrackIds
        )

        let currentTrackDTO = currentTrack.map { track in
            let cleanId = OfflineTrackID.clean(track.id)
            let isLiked = likedTrackIds.contains(track.id) || likedTrackIds.contains(cleanId)
            return SyncTrackDTO(
                from: track,
                hasLyrics: track.hasLyrics,
                isLiked: isLiked
            )
        }

        // Read live player/HAL clock directly so timestamps stay accurate even when the macOS window is in another Space.
        let positionMs = Int64(max(0, livePlaybackTimeSeconds * 1000.0))
        let durationMs = Int64(max(0, liveDurationSeconds * 1000.0))

        let codecDisplay = currentStreamInfo?.displayCodec
        let bitDepth: Int? = currentStreamInfo?.isLossless == true ? 24 : 16
        let outputInfo = CoreAudioDeviceManager.shared.currentOutputInfo(
            preferredUID: qualitySettings.audioOutputDeviceUID,
            activeDeviceName: activeOutputDeviceName,
            activeSampleRate: activeDeviceSampleRate,
            codecDisplay: codecDisplay,
            bitDepth: bitDepth,
            isBitPerfect: isExclusiveHogActive
        )

        return PlaybackStateSnapshot(
            activeOwnerId: ownerId,
            isPlaying: isRemoteControlled ? false : isPlaying,
            isBuffering: isRemoteControlled ? false : isLoading,
            positionMs: positionMs,
            durationMs: durationMs,
            playbackRate: (!isRemoteControlled && isPlaying) ? 1.0 : 0.0,
            volume: volume,
            isVolumeFixed: isVolumeBypassedForBitPerfect,
            repeatMode: repeatMode,
            isShuffled: isShuffleEnabled,
            lastPlayActionAtMs: isRemoteControlled ? nil : lastPlayActionAtMs,
            audioOutputInfo: outputInfo,
            currentTrack: isRemoteControlled ? nil : currentTrackDTO,
            queueVersion: queueVersion,
            currentQueueIndex: slice.currentQueueIndex,
            totalQueueCount: slice.totalQueueCount,
            queueWindowStart: slice.queueWindowStart,
            queueWindow: slice.queueWindow,
            rotorState: rotorState
        )
    }

    private func startPlaybackWithMicroFadeIn(durationMs: Int) {
        handoffFadeTask?.cancel()
        let destinationVolume = self.volume
        player.volume = 0
        player.play()
        lastAppliedMicroFadeMs = durationMs

        handoffFadeTask = Task { @MainActor [weak self] in
            let steps = 6
            let stepDuration = Duration.milliseconds(max(10, durationMs / steps))
            for step in 1...steps {
                try? await Task.sleep(for: stepDuration)
                guard let self, !Task.isCancelled, !self.isRemoteControlled else { return }
                let fraction = Float(step) / Float(steps)
                self.player.volume = destinationVolume * fraction
            }
            if let self, !Task.isCancelled, !self.isRemoteControlled {
                self.player.volume = destinationVolume
            }
        }
    }

    private func cleanupObservers() {
        if let token = timeObserverToken {
            player.removeTimeObserver(token)
            timeObserverToken = nil
        }
        detachItemObservers()
        if let sleepObs = sleepObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(sleepObs)
            sleepObserver = nil
        }
        if let wakeObs = wakeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(wakeObs)
            wakeObserver = nil
        }
        for obs in appObservers {
            NotificationCenter.default.removeObserver(obs)
        }
        appObservers.removeAll()
    }
}
