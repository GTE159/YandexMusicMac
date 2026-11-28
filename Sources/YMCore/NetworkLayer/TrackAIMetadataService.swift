import Foundation
import Observation

// MARK: - Network Endpoint Extension

public extension YMNetworkClient {
    /// Fetches official track credits (`GET /tracks/{id}/credits`), which carry
    /// Yandex Music's `"Использование ИИ"` / `"AI use"` disclosure when present.
    func fetchTrackCredits(trackId: String) async throws -> [YMTrackCreditItem] {
        let numericId = OfflineTrackID.clean(trackId)
        guard !numericId.isEmpty else { return [] }
        let result: YMTrackCreditsResult = try await request(
            endpoint: "/tracks/\(Self.escapePath(numericId))/credits"
        )
        return result.credits ?? []
    }
}

// MARK: - Fine-Grained Observable State

/// Isolated per-track AI disclosure state so row badges update without invalidating sibling list rows.
@Observable
@MainActor
public final class TrackAIStatusState {
    public var status: YMAIGenerationStatus

    public init(status: YMAIGenerationStatus = .unknown) {
        self.status = status
    }
}

/// Request scheduling priority for `/tracks/{id}/credits` lookups.
public enum TrackAIPrefetchPriority: Int, Sendable, Comparable {
    case normal = 0
    case high = 1

    public static func < (lhs: TrackAIPrefetchPriority, rhs: TrackAIPrefetchPriority) -> Bool {
        lhs.rawValue < rhs.rawValue
    }
}

// MARK: - AI Metadata Coordinator & Bounded Cache

/// Coordinates throttled fetching and bounded LRU caching of Yandex Music AI-generation credits.
/// - Isolated per-track `@Observable` leaves prevent list-wide SwiftUI re-renders during scroll.
/// - Bounded in-memory LRU cache (`maxCachedTracks`) keeps footprint tiny (< 100 KB).
/// - Transient HTTP/network failures remain `.unknown` with cooldown instead of poisoning cache.
@Observable
@MainActor
public final class TrackAIMetadataStore {
    public static let shared = TrackAIMetadataStore()

    private static let showBadgesDefaultsKey = "ym_show_ai_track_badges"

    public typealias CreditsFetcher = @Sendable (String) async throws -> [YMTrackCreditItem]

    public var isShowingAIBadges: Bool {
        didSet {
            userDefaults?.set(isShowingAIBadges, forKey: Self.showBadgesDefaultsKey)
            if !isShowingAIBadges {
                cancelQueuedPrefetches()
            }
        }
    }

    private struct CachedEntry {
        let status: YMAIGenerationStatus
        let fetchedAt: Date
    }

    @ObservationIgnored private let maxCachedTracks: Int
    @ObservationIgnored private let maxTrackedStates: Int
    @ObservationIgnored private let maxConcurrentRequests: Int
    @ObservationIgnored private let maxPendingNormalQueue: Int
    @ObservationIgnored private let negativeCacheTTL: TimeInterval
    @ObservationIgnored private let positiveCacheTTL: TimeInterval
    @ObservationIgnored private let fetcher: CreditsFetcher
    @ObservationIgnored private let clock: @Sendable () -> Date
    @ObservationIgnored private let userDefaults: UserDefaults?

    @ObservationIgnored private var trackStates: [String: TrackAIStatusState] = [:]
    @ObservationIgnored private var stateOrder: [String] = []

    @ObservationIgnored private var resolvedCache: [String: CachedEntry] = [:]
    @ObservationIgnored private var resolvedOrder: [String] = []

    @ObservationIgnored private var errorRetryUntil: [String: Date] = [:]

    @ObservationIgnored private var highQueue: [String] = []
    @ObservationIgnored private var normalQueue: [String] = []
    @ObservationIgnored private var queuedPriorities: [String: TrackAIPrefetchPriority] = [:]
    @ObservationIgnored private var activeTasks: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private var awaiters: [String: [CheckedContinuation<YMAIGenerationStatus, Never>]] = [:]

    public init(
        maxCachedTracks: Int = 500,
        maxConcurrentRequests: Int = 4,
        maxPendingNormalQueue: Int = 48,
        negativeCacheTTL: TimeInterval = 30 * 60,
        positiveCacheTTL: TimeInterval = 2 * 60 * 60,
        initialShowAIBadges: Bool? = nil,
        userDefaults: UserDefaults? = .standard,
        clock: @escaping @Sendable () -> Date = { Date() },
        fetcher: @escaping CreditsFetcher = { trackId in
            try await YMNetworkClient.shared.fetchTrackCredits(trackId: trackId)
        }
    ) {
        self.maxCachedTracks = max(1, maxCachedTracks)
        self.maxTrackedStates = max(maxCachedTracks * 2, 100)
        self.maxConcurrentRequests = max(1, maxConcurrentRequests)
        self.maxPendingNormalQueue = max(1, maxPendingNormalQueue)
        self.negativeCacheTTL = negativeCacheTTL
        self.positiveCacheTTL = positiveCacheTTL
        self.userDefaults = userDefaults
        self.clock = clock
        self.fetcher = fetcher

        if let initialShowAIBadges {
            self.isShowingAIBadges = initialShowAIBadges
        } else if let stored = userDefaults?.object(forKey: Self.showBadgesDefaultsKey) as? Bool {
            self.isShowingAIBadges = stored
        } else {
            self.isShowingAIBadges = true
        }
    }

    // MARK: - Public API

    /// Normalizes composite Yandex track IDs (`"12345:6789"`) to clean IDs (`"12345"`).
    public static func normalizeTrackId(_ trackId: String) -> String {
        OfflineTrackID.clean(trackId).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Returns the isolated per-track observable state object for a row or player view.
    public func state(for trackId: String) -> TrackAIStatusState {
        let cleanId = Self.normalizeTrackId(trackId)
        if let existing = trackStates[cleanId] {
            touchStateOrder(cleanId)
            if let fresh = freshCachedStatus(for: cleanId), existing.status != fresh {
                existing.status = fresh
            }
            return existing
        }

        let initial = freshCachedStatus(for: cleanId) ?? .unknown
        let created = TrackAIStatusState(status: initial)
        if !cleanId.isEmpty {
            trackStates[cleanId] = created
            touchStateOrder(cleanId)
            evictStatesIfNeeded()
        }
        return created
    }

    /// Schedules background lookup for a visible list row (`TrackTableView`, `ChartView`).
    public func prefetch(trackId: String) {
        ensureLoaded(trackId: trackId, priority: .normal)
    }

    /// Removes an unstarted `.normal` prefetch when a row scrolls off screen.
    public func cancelPrefetch(trackId: String) {
        let cleanId = Self.normalizeTrackId(trackId)
        guard queuedPriorities[cleanId] == .normal else { return }
        queuedPriorities.removeValue(forKey: cleanId)
        normalQueue.removeAll { $0 == cleanId }
    }

    /// Ensures AI credits are loaded for `trackId` (`priority: .high` jumps ahead of scroll prefetches).
    public func ensureLoaded(trackId: String, priority: TrackAIPrefetchPriority = .normal) {
        guard isShowingAIBadges else { return }
        let cleanId = Self.normalizeTrackId(trackId)
        guard !Self.shouldSkipTrackId(cleanId) else { return }

        if let cached = freshCachedStatus(for: cleanId) {
            if let existing = trackStates[cleanId], existing.status != cached {
                existing.status = cached
            }
            return
        }

        if isCoolingDown(cleanId) {
            return
        }

        if activeTasks[cleanId] != nil {
            return
        }

        enqueue(cleanId: cleanId, priority: priority)
        pumpQueue()
    }

    /// Asynchronously resolves AI status for `trackId`, awaiting any queued or in-flight request.
    @discardableResult
    public func resolve(trackId: String, priority: TrackAIPrefetchPriority = .high) async -> YMAIGenerationStatus {
        guard isShowingAIBadges else { return .unknown }
        let cleanId = Self.normalizeTrackId(trackId)
        guard !Self.shouldSkipTrackId(cleanId) else { return .unknown }

        if let cached = freshCachedStatus(for: cleanId) {
            if let existing = trackStates[cleanId], existing.status != cached {
                existing.status = cached
            }
            return cached
        }

        if isCoolingDown(cleanId) {
            return .unknown
        }

        return await withCheckedContinuation { continuation in
            awaiters[cleanId, default: []].append(continuation)
            if activeTasks[cleanId] == nil {
                enqueue(cleanId: cleanId, priority: priority)
                pumpQueue()
            } else if queuedPriorities[cleanId] == .normal && priority == .high {
                enqueue(cleanId: cleanId, priority: .high)
            }
        }
    }

    /// Clears cached statuses and cancels in-flight/queued credits requests.
    public func clearCache() {
        cancelAllTasksAndQueues()
        resolvedCache.removeAll()
        resolvedOrder.removeAll()
        errorRetryUntil.removeAll()
        for state in trackStates.values {
            state.status = .unknown
        }
        trackStates.removeAll()
        stateOrder.removeAll()
    }

    // MARK: - Scheduling & Execution

    private static func shouldSkipTrackId(_ cleanId: String) -> Bool {
        cleanId.isEmpty
            || cleanId.hasPrefix("placeholder")
            || cleanId.hasPrefix("spacer")
    }

    private func freshCachedStatus(for cleanId: String) -> YMAIGenerationStatus? {
        guard let entry = resolvedCache[cleanId] else { return nil }
        let ttl = entry.status.isAIGenerated ? positiveCacheTTL : negativeCacheTTL
        if clock().timeIntervalSince(entry.fetchedAt) >= ttl {
            resolvedCache.removeValue(forKey: cleanId)
            resolvedOrder.removeAll { $0 == cleanId }
            return nil
        }
        touchCacheOrder(cleanId)
        return entry.status
    }

    private func isCoolingDown(_ cleanId: String) -> Bool {
        guard let until = errorRetryUntil[cleanId] else { return false }
        if clock() < until {
            return true
        }
        errorRetryUntil.removeValue(forKey: cleanId)
        return false
    }

    private func enqueue(cleanId: String, priority: TrackAIPrefetchPriority) {
        if let existingPriority = queuedPriorities[cleanId] {
            if priority > existingPriority {
                normalQueue.removeAll { $0 == cleanId }
                highQueue.removeAll { $0 == cleanId }
                highQueue.append(cleanId)
                queuedPriorities[cleanId] = .high
            } else if priority == .normal {
                // Move recently appeared row to the tail (LIFO priority within visible viewport)
                normalQueue.removeAll { $0 == cleanId }
                normalQueue.append(cleanId)
            }
            return
        }

        queuedPriorities[cleanId] = priority
        if priority == .high {
            highQueue.append(cleanId)
        } else {
            normalQueue.append(cleanId)
            while normalQueue.count > maxPendingNormalQueue {
                let dropped = normalQueue.removeFirst()
                if queuedPriorities[dropped] == .normal {
                    queuedPriorities.removeValue(forKey: dropped)
                }
                if let waiting = awaiters.removeValue(forKey: dropped) {
                    for cont in waiting {
                        cont.resume(returning: .unknown)
                    }
                }
            }
        }
    }

    private func pumpQueue() {
        while activeTasks.count < maxConcurrentRequests {
            let nextId: String?
            if let high = highQueue.popLast() {
                nextId = high
            } else if let normal = normalQueue.popLast() {
                nextId = normal
            } else {
                nextId = nil
            }

            guard let cleanId = nextId else { break }
            queuedPriorities.removeValue(forKey: cleanId)
            startFetchTask(for: cleanId)
        }
    }

    private func startFetchTask(for cleanId: String) {
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let credits = try await self.fetcher(cleanId)
                guard !Task.isCancelled else {
                    self.finishRequest(cleanId: cleanId, status: .unknown, retryCooldown: nil, cacheResult: false)
                    return
                }
                let parsed = YMAIGenerationStatus.parse(credits: credits)
                self.finishRequest(cleanId: cleanId, status: parsed, retryCooldown: nil, cacheResult: true)
            } catch is CancellationError {
                self.finishRequest(cleanId: cleanId, status: .unknown, retryCooldown: nil, cacheResult: false)
            } catch let apiError as YMAPIError {
                let cooldown: TimeInterval
                if case .httpError(let statusCode, _) = apiError {
                    if statusCode == 429 {
                        cooldown = 120
                    } else if statusCode == 404 {
                        cooldown = 300
                    } else {
                        cooldown = 20
                    }
                } else {
                    cooldown = 20
                }
                self.finishRequest(cleanId: cleanId, status: .unknown, retryCooldown: cooldown, cacheResult: false)
            } catch {
                self.finishRequest(cleanId: cleanId, status: .unknown, retryCooldown: 20, cacheResult: false)
            }
        }
        activeTasks[cleanId] = task
    }

    private func finishRequest(
        cleanId: String,
        status: YMAIGenerationStatus,
        retryCooldown: TimeInterval?,
        cacheResult: Bool
    ) {
        activeTasks.removeValue(forKey: cleanId)

        if cacheResult {
            errorRetryUntil.removeValue(forKey: cleanId)
            resolvedCache[cleanId] = CachedEntry(status: status, fetchedAt: clock())
            touchCacheOrder(cleanId)
            evictCacheIfNeeded()

            if let state = trackStates[cleanId], state.status != status {
                state.status = status
            }
        } else if let retryCooldown {
            errorRetryUntil[cleanId] = clock().addingTimeInterval(retryCooldown)
            if errorRetryUntil.count > maxCachedTracks {
                let now = clock()
                errorRetryUntil = errorRetryUntil.filter { $0.value > now }
            }
        }

        if let waiting = awaiters.removeValue(forKey: cleanId) {
            for cont in waiting {
                cont.resume(returning: status)
            }
        }

        if isShowingAIBadges {
            pumpQueue()
        }
    }

    private func cancelQueuedPrefetches() {
        for dropped in normalQueue {
            if queuedPriorities[dropped] == .normal {
                queuedPriorities.removeValue(forKey: dropped)
            }
            if let waiting = awaiters.removeValue(forKey: dropped) {
                for cont in waiting {
                    cont.resume(returning: .unknown)
                }
            }
        }
        normalQueue.removeAll()
    }

    private func cancelAllTasksAndQueues() {
        let tasks = activeTasks.values
        activeTasks.removeAll()
        for task in tasks {
            task.cancel()
        }
        highQueue.removeAll()
        normalQueue.removeAll()
        queuedPriorities.removeAll()

        let pendingAwaiters = awaiters
        awaiters.removeAll()
        for waiting in pendingAwaiters.values {
            for cont in waiting {
                cont.resume(returning: .unknown)
            }
        }
    }

    // MARK: - LRU Maintenance

    private func touchCacheOrder(_ cleanId: String) {
        if let idx = resolvedOrder.firstIndex(of: cleanId) {
            resolvedOrder.remove(at: idx)
        }
        resolvedOrder.append(cleanId)
    }

    private func evictCacheIfNeeded() {
        while resolvedOrder.count > maxCachedTracks {
            let oldest = resolvedOrder.removeFirst()
            resolvedCache.removeValue(forKey: oldest)
        }
    }

    private func touchStateOrder(_ cleanId: String) {
        guard !cleanId.isEmpty else { return }
        if let idx = stateOrder.firstIndex(of: cleanId) {
            stateOrder.remove(at: idx)
        }
        stateOrder.append(cleanId)
    }

    private func evictStatesIfNeeded() {
        while stateOrder.count > maxTrackedStates {
            let oldest = stateOrder.removeFirst()
            trackStates.removeValue(forKey: oldest)
        }
    }
}
