import Foundation
import Observation
#if canImport(AppKit)
import AppKit
#endif

public struct ConnectedPeerInfo: Sendable, Equatable {
    public let peerId: String
    public let peerName: String
    public let capabilities: FlowSyncCapabilities?

    public init(peerId: String, peerName: String, capabilities: FlowSyncCapabilities? = nil) {
        self.peerId = peerId
        self.peerName = peerName
        self.capabilities = capabilities
    }
}

public enum FlowSyncHandoffState: Sendable, Equatable {
    case idle
    case preparingIncoming(targetOwnerId: String, fromPeerId: String)
    case preparingOutgoing(targetOwnerId: String)
    case awaitingCommit(targetOwnerId: String, previousOwnerId: String)
    case failed(reason: HandoffAbortReason, message: String)

    public var isInProgress: Bool {
        switch self {
        case .preparingIncoming, .preparingOutgoing, .awaitingCommit:
            return true
        case .idle, .failed:
            return false
        }
    }
}

public struct FlowSyncCoordinatorConfig: Sendable {
    public let heartbeatIntervalSeconds: TimeInterval
    public let interpolationIntervalMs: Int
    public let seekThrottleSeconds: TimeInterval
    public let seekLockDurationSeconds: TimeInterval
    public let volumeThrottleSeconds: TimeInterval
    public let volumeLockDurationSeconds: TimeInterval
    public let shortDisconnectGraceSeconds: TimeInterval
    public let handoffTimeoutMs: Int
    public let inactivityMinuteScaleSeconds: TimeInterval
    public let handoffCooldownMs: Int

    public init(
        heartbeatIntervalSeconds: TimeInterval = 2.0,
        interpolationIntervalMs: Int = 200,
        seekThrottleSeconds: TimeInterval = 0.150,
        seekLockDurationSeconds: TimeInterval = 0.700,
        volumeThrottleSeconds: TimeInterval = 0.100,
        volumeLockDurationSeconds: TimeInterval = 0.600,
        shortDisconnectGraceSeconds: TimeInterval = 45.0,
        handoffTimeoutMs: Int = 18000,
        inactivityMinuteScaleSeconds: TimeInterval = 60.0,
        handoffCooldownMs: Int = 2500
    ) {
        self.heartbeatIntervalSeconds = heartbeatIntervalSeconds
        self.interpolationIntervalMs = interpolationIntervalMs
        self.seekThrottleSeconds = seekThrottleSeconds
        self.seekLockDurationSeconds = seekLockDurationSeconds
        self.volumeThrottleSeconds = volumeThrottleSeconds
        self.volumeLockDurationSeconds = volumeLockDurationSeconds
        self.shortDisconnectGraceSeconds = shortDisconnectGraceSeconds
        self.handoffTimeoutMs = handoffTimeoutMs
        self.inactivityMinuteScaleSeconds = inactivityMinuteScaleSeconds
        self.handoffCooldownMs = handoffCooldownMs
    }

    public static let specDefault = FlowSyncCoordinatorConfig()
}

/// Central @MainActor coordinator for FlowSync v1 on macOS:
/// - Owns Single Active Owner state (`activeOwnerId` / `isRemoteControlled`)
/// - Runs 2-phase transactional handoff (`handoff_prepare` / `handoff_ready` / `handoff_commit` / `handoff_abort`)
/// - Coordinates `MacBluetoothHandoffController`, `AudioPlayerEngine`, and `RotorService`
/// - Handles clock-skew-safe progress interpolation (`systemUptime` + `rttMs/2`), 2s heartbeat,
///   700ms seek lock, 15s disconnect grace, `pauseOnRemoteLostTimeoutMinutes`, and Last Active Play Wins.
@Observable
@MainActor
public final class FlowSyncCoordinator {
    public static let shared = FlowSyncCoordinator()

    // MARK: - UserDefaults Keys

    private enum DefaultsKey {
        static let isEnabled = "flowsync_enabled"
        static let autoManageBluetooth = "flowsync_auto_manage_bluetooth"
        static let headphoneMode = "flowsync_headphone_mode"
        static let pauseOnRemoteLostMinutes = "flowsync_pause_on_remote_lost_minutes"
        static let preferredHeadphoneMac = "flowsync_preferred_headphone_mac"
        static let preferredHeadphoneName = "flowsync_preferred_headphone_name"
        static let transportMode = "flowsync_transport_mode"
    }

    // MARK: - Persistent Settings

    public var isEnabled: Bool {
        didSet {
            defaults.set(isEnabled, forKey: DefaultsKey.isEnabled)
            if isEnabled {
                Task { await start() }
            } else {
                Task { await stop() }
            }
        }
    }

    public var autoManageBluetooth: Bool {
        didSet {
            defaults.set(autoManageBluetooth, forKey: DefaultsKey.autoManageBluetooth)
        }
    }

    public var headphoneMode: HeadphoneMode {
        didSet {
            defaults.set(headphoneMode.rawValue, forKey: DefaultsKey.headphoneMode)
        }
    }

    public var pauseOnRemoteLostTimeoutMinutes: Int {
        didSet {
            defaults.set(pauseOnRemoteLostTimeoutMinutes, forKey: DefaultsKey.pauseOnRemoteLostMinutes)
        }
    }

    public var preferredHeadphoneMac: String? {
        didSet {
            defaults.set(preferredHeadphoneMac, forKey: DefaultsKey.preferredHeadphoneMac)
        }
    }

    public var preferredHeadphoneName: String? {
        didSet {
            defaults.set(preferredHeadphoneName, forKey: DefaultsKey.preferredHeadphoneName)
        }
    }

    public var transportMode: FlowSyncTransportMode {
        didSet {
            defaults.set(transportMode.rawValue, forKey: DefaultsKey.transportMode)
            if let composite = transport as? CompositeFlowSyncTransport {
                let mode = transportMode
                Task { await composite.setTransportMode(mode) }
            }
        }
    }

    // MARK: - Observable State

    public private(set) var localDeviceId: String = ""
    public private(set) var activeOwnerId: String = ""
    public private(set) var transportState: FlowSyncTransportState = .stopped
    public private(set) var activeChannel: FlowSyncChannelKind = .none
    public private(set) var bleStatus: FlowSyncBleServerStatus = .stopped
    public private(set) var connectedPeer: ConnectedPeerInfo?
    public private(set) var lastKnownPeer: PairedPeerRecord?
    public private(set) var pairedPeers: [PairedPeerRecord] = []
    public private(set) var pairingSession: PairingSession?
    public private(set) var pairingRemainingSeconds: Int = 0
    public private(set) var handoffState: FlowSyncHandoffState = .idle
    public private(set) var rttMs: Double = 0
    public private(set) var lastErrorMessage: String?
    public private(set) var stateRevision: Int64 = 0
    public private(set) var canToggleBluetoothPower: Bool = false
    public private(set) var pairedAudioDevices: [BluetoothDeviceSnapshot] = []
    public private(set) var sharedAudioPool: [SharedAudioDeviceDTO] = []
    public private(set) var isPeerTemporarilyDisconnected: Bool = false
    public private(set) var isPeerSleeping: Bool = false
    public private(set) var currentWaveVibe: String = YMWaveVibePreset.defaultWave.rawValue
    public private(set) var seekLockUntilUptime: TimeInterval = 0
    public private(set) var volumeLockUntilUptime: TimeInterval = 0

    public var isLocalOwner: Bool {
        localDeviceId.isEmpty || activeOwnerId == localDeviceId
    }

    public var isRemoteControlled: Bool {
        !isLocalOwner
    }

    // MARK: - Dependencies & Internals

    private let transport: any FlowSyncTransport
    private let security: FlowSyncSecurity
    public let assetManager = FlowSyncAssetManager()
    private let bluetoothController: MacBluetoothHandoffController
    private let audioEngine: AudioPlayerEngine
    private let rotorService: RotorService
    private let likesService: LikesService
    private let savedWaveStore: SavedWavePresetStore
    private let defaults: UserDefaults
    private let config: FlowSyncCoordinatorConfig
    private let uptimeProvider: @Sendable () -> TimeInterval
    private let epochMsProvider: @Sendable () -> Int64

    private var revisionGuard = FlowSyncRevisionGuard()
    private var lastPublishedQueueVersion: Int64 = -1
    private var lastPublishedQueueWindowRange: ClosedRange<Int>?
    private var lastPublishedQueueTotalCount: Int = -1
    private var lastRemoteSnapshot: PlaybackStateSnapshot?
    private var localOwnerUid: String?
    private var remoteAudioDevices: [SharedAudioDeviceDTO] = []
    private var syncActivityToken: NSObjectProtocol?
    private var playbackSleepActivityToken: NSObjectProtocol?
    private var playbackSleepGraceTask: Task<Void, Never>?
    private var lastPlaybackOrCommandUptime: TimeInterval = 0
    private var awaitingReconnectResolution: Bool = false
    private var reconnectResolutionTimeoutTask: Task<Void, Never>?

    // Clock-skew-safe remote interpolation anchor
    private var remoteAnchorPositionMs: Int64 = 0
    private var remoteAnchorUptime: TimeInterval = 0
    private var remoteAnchorRate: Double = 0
    private var remoteAnchorDurationMs: Int64 = 0

    // Throttling timestamps (monotonic uptime) & trailing coalescers
    private var lastSeekSentUptime: TimeInterval = 0
    private var lastVolumeSentUptime: TimeInterval = 0
    private var pendingThrottledSeekCommand: CommandPayload?
    private var seekThrottleFlushTask: Task<Void, Never>?
    private var pendingThrottledVolumeCommand: CommandPayload?
    private var volumeThrottleFlushTask: Task<Void, Never>?
    private var lastBtHandoffCompletedUptime: TimeInterval = 0
    private var pendingAckWaiters: [String: CheckedContinuation<AckPayload?, Never>] = [:]
    private var pendingPeerAudioOutputAfterHandoff: CommandPayload?
    private var suppressBtConnectForActiveHandoff: Bool = false

    private func awaitBtHandoffCooldownIfNeeded() async {
        guard lastBtHandoffCompletedUptime > 0 else { return }
        let elapsedMs = Int((uptimeProvider() - lastBtHandoffCompletedUptime) * 1000.0)
        let remainingMs = config.handoffCooldownMs - elapsedMs
        if remainingMs > 0 {
            try? await Task.sleep(for: .milliseconds(remainingMs))
        }
    }

    // Pending handoff contexts
    private struct PendingIncomingContext {
        let fromPeerId: String
        let previousOwnerId: String
        let prepare: HandoffPreparePayload
    }

    private struct PendingOutgoingContext {
        let targetPeerId: String
        let headphoneMac: String?
        let headphoneMode: HeadphoneMode
        let transferHeadphones: Bool
        let isPullToLocal: Bool
        let bluetoothAlreadyReleased: Bool

        init(
            targetPeerId: String,
            headphoneMac: String?,
            headphoneMode: HeadphoneMode,
            transferHeadphones: Bool,
            isPullToLocal: Bool,
            bluetoothAlreadyReleased: Bool = false
        ) {
            self.targetPeerId = targetPeerId
            self.headphoneMac = headphoneMac
            self.headphoneMode = headphoneMode
            self.transferHeadphones = transferHeadphones
            self.isPullToLocal = isPullToLocal
            self.bluetoothAlreadyReleased = bluetoothAlreadyReleased
        }
    }

    private var pendingIncomingHandoff: PendingIncomingContext?
    private var pendingOutgoingHandoff: PendingOutgoingContext?

    // Background Tasks
    private var isStarted: Bool = false
    private var eventListenerTask: Task<Void, Never>?
    private var heartbeatTask: Task<Void, Never>?
    private var interpolationTask: Task<Void, Never>?
    private var pairingCountdownTask: Task<Void, Never>?
    private var handoffTimeoutTask: Task<Void, Never>?
    private var disconnectGraceTask: Task<Void, Never>?
    private var remoteInactivityTask: Task<Void, Never>?

    public init(
        transport: (any FlowSyncTransport)? = nil,
        security: FlowSyncSecurity = .shared,
        bluetoothController: MacBluetoothHandoffController = .shared,
        audioEngine: AudioPlayerEngine = .shared,
        rotorService: RotorService = .shared,
        likesService: LikesService = .shared,
        savedWaveStore: SavedWavePresetStore = .shared,
        defaults: UserDefaults = .standard,
        config: FlowSyncCoordinatorConfig = .specDefault,
        uptimeProvider: @escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
        epochMsProvider: @escaping @Sendable () -> Int64 = { Int64(Date().timeIntervalSince1970 * 1000) }
    ) {
        self.security = security
        self.bluetoothController = bluetoothController
        self.audioEngine = audioEngine
        self.rotorService = rotorService
        self.likesService = likesService
        self.savedWaveStore = savedWaveStore
        self.defaults = defaults
        self.config = config
        self.uptimeProvider = uptimeProvider
        self.epochMsProvider = epochMsProvider

        if let transport {
            self.transport = transport
        } else {
            self.transport = CompositeFlowSyncTransport(
                lanTransport: FlowSyncServer(security: security),
                bleTransport: FlowSyncBleServer(security: security)
            )
        }

        if let modeRaw = defaults.string(forKey: DefaultsKey.transportMode),
           let mode = FlowSyncTransportMode(rawValue: modeRaw) {
            self.transportMode = mode
        } else {
            self.transportMode = .auto
        }

        if defaults.object(forKey: DefaultsKey.isEnabled) != nil {
            self.isEnabled = defaults.bool(forKey: DefaultsKey.isEnabled)
        } else {
            self.isEnabled = true
        }

        if defaults.object(forKey: DefaultsKey.autoManageBluetooth) != nil {
            self.autoManageBluetooth = defaults.bool(forKey: DefaultsKey.autoManageBluetooth)
        } else {
            self.autoManageBluetooth = true
        }

        if let modeRaw = defaults.string(forKey: DefaultsKey.headphoneMode),
           let mode = HeadphoneMode(rawValue: modeRaw) {
            self.headphoneMode = mode
        } else {
            self.headphoneMode = .singlePointAuto
        }

        if defaults.object(forKey: DefaultsKey.pauseOnRemoteLostMinutes) != nil {
            self.pauseOnRemoteLostTimeoutMinutes = max(0, defaults.integer(forKey: DefaultsKey.pauseOnRemoteLostMinutes))
        } else {
            self.pauseOnRemoteLostTimeoutMinutes = 5
        }

        self.preferredHeadphoneMac = defaults.string(forKey: DefaultsKey.preferredHeadphoneMac)
        self.preferredHeadphoneName = defaults.string(forKey: DefaultsKey.preferredHeadphoneName)

        wireAudioEngineCallbacks()
    }

    // MARK: - Lifecycle

    public func startIfEnabled(ownerUid: String? = nil) async {
        if let ownerUid {
            await updateAuthContext(ownerUid: ownerUid)
        }
        guard isEnabled else { return }
        await start()
    }

    public func start() async {
        guard !isStarted else { return }
        isStarted = true

        if audioEngine === AudioPlayerEngine.shared {
            WaveSessionController.shared.installAudioEngineHooks()
        }
        if localDeviceId.isEmpty {
            localDeviceId = await security.localDeviceId()
        }
        if activeOwnerId.isEmpty {
            activeOwnerId = localDeviceId
        }
        await refreshSystemInfo()

        let canToggle = await bluetoothController.canToggleBluetoothPower
        let caps = FlowSyncCapabilities(
            supportsBtHandoff: true,
            canToggleBluetoothPower: canToggle,
            supportsWol: true,
            supportsLossless: true,
            supportsBleTransport: true,
            supportsAssetTransfer: true
        )
        let snapshotProvider: @Sendable () async -> PlaybackStateSnapshot = { [weak self] in
            guard let self else {
                return PlaybackStateSnapshot.empty(ownerId: "")
            }
            return await self.buildCurrentSnapshot(includeQueueWindow: true)
        }

        if let composite = transport as? CompositeFlowSyncTransport {
            await composite.setSnapshotProvider(snapshotProvider)
            await composite.updateCapabilities(caps)
            await composite.setTransportMode(transportMode)
            await bluetoothController.setBleSyncActiveProvider { [weak composite] in
                guard let composite else { return false }
                return await composite.hasActiveBleConnection
            }
        } else if let server = transport as? FlowSyncServer {
            await server.setSnapshotProvider(snapshotProvider)
            await server.updateCapabilities(caps)
        }

        await setupAssetTransferHooks()
        startListeningTransportEvents()
        startHeartbeatLoop()

        do {
            try await transport.start()
        } catch {
            lastErrorMessage = error.localizedDescription
            transportState = .failed(error.localizedDescription)
        }
    }

    private func setupAssetTransferHooks() async {
        await assetManager.setRequestSender { [weak self] req in
            guard let self else { return false }
            let peerId = await MainActor.run {
                self.handoffState.isInProgress ? nil : self.connectedPeer?.peerId
            }
            guard let peerId else { return false }
            do {
                try await self.sendEnvelope(payload: .assetRequest(req), to: peerId)
                return true
            } catch {
                return false
            }
        }

        ImagePipeline.shared.peerCoverFallback = { [weak self] coverUri in
            guard let self else { return nil }
            let info = await MainActor.run { () -> (supported: Bool, trackId: String, preferL2cap: Bool, maxDimensionPx: Int) in
                let supported = self.connectedPeer?.capabilities?.supportsAssetTransfer == true
                let trackId = self.lastRemoteSnapshot?.currentTrack?.id ?? "cover"
                let preferL2cap = self.activeChannel == .ble && (self.connectedPeer?.capabilities?.bleL2capPsm ?? 0) > 0
                let maxDim = self.activeChannel == .lan ? 600 : 320
                return (supported, trackId, preferL2cap, maxDim)
            }
            guard info.supported else { return nil }
            return await self.assetManager.fetchCoverFromPeer(
                trackId: info.trackId,
                coverUri: coverUri,
                preferL2cap: info.preferL2cap,
                maxDimensionPx: info.maxDimensionPx
            )
        }

        await YMNetworkClient.shared.setPeerLyricsFallback { [weak self] cleanTrackId, wantLrc in
            guard let self else { return nil }
            let info = await MainActor.run { () -> (supported: Bool, preferL2cap: Bool) in
                let supported = self.connectedPeer?.capabilities?.supportsAssetTransfer == true
                let preferL2cap = self.activeChannel == .ble && (self.connectedPeer?.capabilities?.bleL2capPsm ?? 0) > 0
                return (supported, preferL2cap)
            }
            guard info.supported else { return nil }
            return await self.assetManager.fetchLyricsFromPeer(
                trackId: cleanTrackId,
                wantLrc: wantLrc,
                preferL2cap: info.preferL2cap
            )
        }
    }

    private func handleIncomingAssetRequest(_ request: AssetRequestPayload, from peerId: String) async {
        if handoffState.isInProgress {
            try? await sendEnvelope(
                payload: .assetResponse(
                    AssetResponsePayload(
                        requestId: request.requestId,
                        kind: request.kind,
                        trackId: request.trackId,
                        coverUri: request.coverUri,
                        found: false,
                        errorReason: "BUSY_HANDOFF"
                    )
                ),
                to: peerId
            )
            return
        }

        let composite = transport as? CompositeFlowSyncTransport
        let channel = activeChannel

        if request.kind == .lyricsLrc || request.kind == .lyricsPlain {
            guard let text = await assetManager.prepareLyricsForRequest(request), !text.isEmpty else {
                try? await sendEnvelope(
                    payload: .assetResponse(
                        AssetResponsePayload(
                            requestId: request.requestId,
                            kind: request.kind,
                            trackId: request.trackId,
                            coverUri: request.coverUri,
                            found: false,
                            errorReason: "NOT_FOUND"
                        )
                    ),
                    to: peerId
                )
                return
            }

            let utf8Data = Data(text.utf8)
            if channel == .ble, utf8Data.count > 16 * 1024, request.preferL2cap, let composite {
                let meta = L2capAssetMeta(
                    requestId: request.requestId,
                    kind: request.kind,
                    trackId: request.trackId,
                    coverUri: request.coverUri,
                    mimeType: "text/plain; charset=utf-8"
                )
                if (try? await composite.sendAssetViaL2cap(peerId: peerId, meta: meta, rawBytes: utf8Data)) == true {
                    try? await sendEnvelope(
                        payload: .assetResponse(
                            AssetResponsePayload(
                                requestId: request.requestId,
                                kind: request.kind,
                                trackId: request.trackId,
                                coverUri: request.coverUri,
                                found: true,
                                deliveredViaL2cap: true,
                                mimeType: "text/plain; charset=utf-8"
                            )
                        ),
                        to: peerId
                    )
                    return
                }
            }

            try? await sendEnvelope(
                payload: .assetResponse(
                    AssetResponsePayload(
                        requestId: request.requestId,
                        kind: request.kind,
                        trackId: request.trackId,
                        coverUri: request.coverUri,
                        found: true,
                        deliveredViaL2cap: false,
                        mimeType: "text/plain; charset=utf-8",
                        textContent: text
                    )
                ),
                to: peerId
            )
            return
        }

        // Cover / CoverThumb
        let tryL2cap = (channel == .ble && request.preferL2cap && composite != nil)
        if tryL2cap, let composite {
            if let prepared = await assetManager.prepareCoverForRequest(request, channel: .bleL2cap) {
                let meta = L2capAssetMeta(
                    requestId: request.requestId,
                    kind: request.kind,
                    trackId: request.trackId,
                    coverUri: request.coverUri,
                    mimeType: prepared.mimeType
                )
                if (try? await composite.sendAssetViaL2cap(peerId: peerId, meta: meta, rawBytes: prepared.jpegData)) == true {
                    try? await sendEnvelope(
                        payload: .assetResponse(
                            AssetResponsePayload(
                                requestId: request.requestId,
                                kind: request.kind,
                                trackId: request.trackId,
                                coverUri: request.coverUri,
                                found: true,
                                deliveredViaL2cap: true,
                                mimeType: prepared.mimeType
                            )
                        ),
                        to: peerId
                    )
                    return
                }
            }
            // Fallback to 192px <= 14 KB over BLE GATT if L2CAP is not open
            if let gattPrepared = await assetManager.prepareCoverForRequest(request, channel: .bleGatt) {
                try? await sendEnvelope(
                    payload: .assetResponse(
                        AssetResponsePayload(
                            requestId: request.requestId,
                            kind: request.kind,
                            trackId: request.trackId,
                            coverUri: request.coverUri,
                            found: true,
                            deliveredViaL2cap: false,
                            mimeType: gattPrepared.mimeType,
                            dataBase64: gattPrepared.jpegData.base64EncodedString()
                        )
                    ),
                    to: peerId
                )
                return
            }
            try? await sendEnvelope(
                payload: .assetResponse(
                    AssetResponsePayload(
                        requestId: request.requestId,
                        kind: request.kind,
                        trackId: request.trackId,
                        coverUri: request.coverUri,
                        found: false,
                        errorReason: "NOT_FOUND"
                    )
                ),
                to: peerId
            )
            return
        }

        let transferChannel: FlowSyncAssetManager.AssetTransferChannel = (channel == .ble) ? .bleGatt : .lan
        guard let prepared = await assetManager.prepareCoverForRequest(request, channel: transferChannel) else {
            try? await sendEnvelope(
                payload: .assetResponse(
                    AssetResponsePayload(
                        requestId: request.requestId,
                        kind: request.kind,
                        trackId: request.trackId,
                        coverUri: request.coverUri,
                        found: false,
                        errorReason: "NOT_FOUND"
                    )
                ),
                to: peerId
            )
            return
        }

        try? await sendEnvelope(
            payload: .assetResponse(
                AssetResponsePayload(
                    requestId: request.requestId,
                    kind: request.kind,
                    trackId: request.trackId,
                    coverUri: request.coverUri,
                    found: true,
                    deliveredViaL2cap: false,
                    mimeType: prepared.mimeType,
                    dataBase64: prepared.jpegData.base64EncodedString()
                )
            ),
            to: peerId
        )
    }

    public func stop() async {
        isStarted = false
        eventListenerTask?.cancel()
        eventListenerTask = nil
        heartbeatTask?.cancel()
        heartbeatTask = nil
        interpolationTask?.cancel()
        interpolationTask = nil
        pairingCountdownTask?.cancel()
        pairingCountdownTask = nil
        handoffTimeoutTask?.cancel()
        handoffTimeoutTask = nil
        disconnectGraceTask?.cancel()
        disconnectGraceTask = nil
        remoteInactivityTask?.cancel()
        remoteInactivityTask = nil
        reconnectResolutionTimeoutTask?.cancel()
        reconnectResolutionTimeoutTask = nil
        awaitingReconnectResolution = false
        playbackSleepGraceTask?.cancel()
        playbackSleepGraceTask = nil
        seekThrottleFlushTask?.cancel()
        seekThrottleFlushTask = nil
        pendingThrottledSeekCommand = nil
        volumeThrottleFlushTask?.cancel()
        volumeThrottleFlushTask = nil
        pendingThrottledVolumeCommand = nil
        pendingPeerAudioOutputAfterHandoff = nil
        suppressBtConnectForActiveHandoff = false
        lastPublishedQueueVersion = -1
        lastPublishedQueueWindowRange = nil
        lastPublishedQueueTotalCount = -1
        let waiters = pendingAckWaiters
        pendingAckWaiters.removeAll()
        for (_, waiter) in waiters {
            waiter.resume(returning: nil)
        }

        await transport.stop()
        releasePlaybackSleepActivityIfNeeded()
        releaseAppNapActivityIfNeeded()
        transportState = .stopped
        activeChannel = .none
        connectedPeer = nil
        isPeerSleeping = false
        remoteAudioDevices = []
        rebuildSharedAudioPool()
    }

    public func updateAuthContext(ownerUid: String?) async {
        let changed = self.localOwnerUid != ownerUid
        self.localOwnerUid = ownerUid
        if changed {
            remoteAudioDevices = []
            rebuildSharedAudioPool()
        }
        if let composite = transport as? CompositeFlowSyncTransport {
            await composite.updateLocalContext(ownerUid: ownerUid)
        } else if let server = transport as? FlowSyncServer {
            await server.updateLocalContext(ownerUid: ownerUid)
        }
        if let ownerUid, !ownerUid.isEmpty {
            savedWaveStore.loadIfNeeded(for: ownerUid)
            if let peer = connectedPeer {
                await sendSavedWavesSnapshot(to: peer.peerId)
            }
        }
    }

    public func refreshSystemInfo() async {
        pairedPeers = await security.pairedPeers()
        if let connected = connectedPeer,
           let matched = pairedPeers.first(where: { $0.peerDeviceId == connected.peerId }) {
            lastKnownPeer = matched
        } else {
            lastKnownPeer = pairedPeers.first
        }
        isPeerSleeping = (connectedPeer == nil && !pairedPeers.isEmpty)
        canToggleBluetoothPower = await bluetoothController.canToggleBluetoothPower
        pairedAudioDevices = await bluetoothController.pairedAudioDevices()
        rebuildSharedAudioPool()
        updatePowerAssertions()
    }

    // MARK: - Pairing Controls

    @discardableResult
    public func startPairing() async -> PairingSession {
        let session = await security.startPairingWindow(ttlSeconds: FlowSyncConstants.pinTTLSeconds)
        pairingSession = session
        updatePairingRemaining(session: session)

        pairingCountdownTask?.cancel()
        pairingCountdownTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard let self, !Task.isCancelled else { return }
                let active = await self.security.activePairingSession()
                self.pairingSession = active
                if let active {
                    self.updatePairingRemaining(session: active)
                } else {
                    self.pairingRemainingSeconds = 0
                    return
                }
            }
        }
        return session
    }

    public func cancelPairing() async {
        pairingCountdownTask?.cancel()
        pairingCountdownTask = nil
        await security.cancelPairingWindow()
        pairingSession = nil
        pairingRemainingSeconds = 0
    }

    public func unpairPeer(deviceId: String) async {
        try? await security.removePeer(deviceId: deviceId)
        pairedPeers = await security.pairedPeers()
        if pairedPeers.isEmpty {
            remoteAudioDevices = []
            lastKnownPeer = nil
            isPeerSleeping = false
            rebuildSharedAudioPool()
        } else if lastKnownPeer?.peerDeviceId == deviceId {
            lastKnownPeer = pairedPeers.first
        }
        updatePowerAssertions()
        if connectedPeer?.peerId == deviceId {
            await transport.disconnectPeer(deviceId, code: FlowSyncConstants.closeCodeUnauthorized, reason: "UNPAIRED")
        }
    }

    private func updatePairingRemaining(session: PairingSession) {
        let remaining = max(0, Int(ceil(session.expiresAt.timeIntervalSinceNow)))
        pairingRemainingSeconds = remaining
    }

    // MARK: - Outgoing & Incoming User-Triggered Handoff

    /// Initiates Mac -> Phone handoff (`handoff_prepare` -> `handoff_ready` -> `handoff_commit`).
    public func initiateHandoffToPeer(
        headphoneMac: String? = nil,
        headphoneName: String? = nil
    ) async {
        guard let peer = connectedPeer else {
            lastErrorMessage = "Телефон не подключён"
            return
        }
        guard isLocalOwner else { return }
        guard !handoffState.isInProgress else { return }
        await (transport as? CompositeFlowSyncTransport)?.closeL2capChannels()

        awaitingReconnectResolution = false
        reconnectResolutionTimeoutTask?.cancel()
        reconnectResolutionTimeoutTask = nil
        lastErrorMessage = nil
        markPlaybackOrCommandActivity()

        let resolvedBTDevice: BluetoothDeviceSnapshot?
        if let explicitMac = headphoneMac {
            resolvedBTDevice = BluetoothDeviceSnapshot(
                address: explicitMac,
                name: headphoneName ?? preferredHeadphoneName ?? "Наушники",
                isConnected: true,
                deviceClassMajor: 0x04
            )
        } else if let prefMac = preferredHeadphoneMac, !prefMac.isEmpty {
            resolvedBTDevice = BluetoothDeviceSnapshot(
                address: prefMac,
                name: preferredHeadphoneName ?? "Наушники",
                isConnected: true,
                deviceClassMajor: 0x04
            )
        } else {
            resolvedBTDevice = await bluetoothController.connectedAudioDevice()
        }

        let transferHeadphones = headphoneMode != .speakersOnly && resolvedBTDevice != nil
        if transferHeadphones && headphoneMode == .singlePointAuto {
            await awaitBtHandoffCooldownIfNeeded()
        }
        let snapshot = await buildCurrentSnapshot(includeQueueWindow: true)

        pendingOutgoingHandoff = PendingOutgoingContext(
            targetPeerId: peer.peerId,
            headphoneMac: resolvedBTDevice?.address,
            headphoneMode: headphoneMode,
            transferHeadphones: transferHeadphones,
            isPullToLocal: false
        )
        handoffState = .preparingOutgoing(targetOwnerId: peer.peerId)

        let preparePayload = HandoffPreparePayload(
            targetOwnerId: peer.peerId,
            snapshot: snapshot,
            transferHeadphones: transferHeadphones,
            headphoneMode: headphoneMode,
            headphoneMac: resolvedBTDevice?.address,
            headphoneName: resolvedBTDevice?.name,
            timeoutMs: config.handoffTimeoutMs
        )

        scheduleHandoffTimeout(timeoutMs: config.handoffTimeoutMs, restoreOwnerId: localDeviceId, peerId: peer.peerId)

        do {
            try await sendEnvelope(payload: .handoffPrepare(preparePayload), to: peer.peerId)
        } catch {
            handoffTimeoutTask?.cancel()
            pendingOutgoingHandoff = nil
            handoffState = .failed(reason: .peerDisconnected, message: error.localizedDescription)
            lastErrorMessage = error.localizedDescription
        }
    }

    /// Initiates Phone -> Mac handoff (Mac prepares stream + BT and sends `handoff_prepare(targetOwnerId: localDeviceId)`).
    public func initiateHandoffToLocal(
        headphoneMac: String? = nil,
        headphoneName: String? = nil
    ) async {
        guard let peer = connectedPeer else {
            lastErrorMessage = "Телефон не подключён"
            return
        }
        guard isRemoteControlled else { return }
        guard !handoffState.isInProgress else { return }
        await (transport as? CompositeFlowSyncTransport)?.closeL2capChannels()

        awaitingReconnectResolution = false
        reconnectResolutionTimeoutTask?.cancel()
        reconnectResolutionTimeoutTask = nil
        lastErrorMessage = nil
        markPlaybackOrCommandActivity()
        let previousOwner = activeOwnerId
        let remoteBTName = (lastRemoteSnapshot?.audioOutputInfo.transport == .bluetooth)
            ? lastRemoteSnapshot?.audioOutputInfo.deviceName
            : nil
        let resolvedName = headphoneName ?? preferredHeadphoneName ?? remoteBTName
        let resolvedMac: String?
        if let explicitOrPref = headphoneMac ?? preferredHeadphoneMac {
            resolvedMac = explicitOrPref
        } else {
            resolvedMac = await bluetoothController.resolveTargetHeadphoneMac(
                macAddress: nil,
                headphoneName: resolvedName
            )
        }
        let transferHeadphones = headphoneMode != .speakersOnly && (
            resolvedMac != nil || resolvedName != nil || lastRemoteSnapshot?.audioOutputInfo.transport == .bluetooth || autoManageBluetooth
        )
        if transferHeadphones && headphoneMode == .singlePointAuto {
            await awaitBtHandoffCooldownIfNeeded()
        }

        handoffState = .preparingIncoming(targetOwnerId: localDeviceId, fromPeerId: peer.peerId)
        pendingOutgoingHandoff = PendingOutgoingContext(
            targetPeerId: localDeviceId,
            headphoneMac: resolvedMac,
            headphoneMode: headphoneMode,
            transferHeadphones: transferHeadphones,
            isPullToLocal: true
        )

        let preparePayload = HandoffPreparePayload(
            targetOwnerId: localDeviceId,
            snapshot: lastRemoteSnapshot,
            transferHeadphones: transferHeadphones,
            headphoneMode: headphoneMode,
            headphoneMac: resolvedMac,
            headphoneName: resolvedName,
            timeoutMs: config.handoffTimeoutMs
        )

        pendingIncomingHandoff = PendingIncomingContext(
            fromPeerId: peer.peerId,
            previousOwnerId: previousOwner,
            prepare: preparePayload
        )

        scheduleHandoffTimeout(timeoutMs: config.handoffTimeoutMs, restoreOwnerId: previousOwner, peerId: peer.peerId)

        let localPrepOk = await runIncomingPreparationSteps(prepare: preparePayload, fromPeerId: peer.peerId, sendReadyOnSuccess: false)
        guard localPrepOk else {
            return
        }

        do {
            try await sendEnvelope(payload: .handoffPrepare(preparePayload), to: peer.peerId)
        } catch {
            await abortIncomingPreparation(reason: .peerDisconnected, restoreOwnerId: previousOwner, message: error.localizedDescription, notifyPeerId: nil)
        }
    }

    // MARK: - Remote Command Sending (Remote Controller Mode)

    public func sendRemoteCommand(_ command: CommandPayload) {
        guard isRemoteControlled, let peer = connectedPeer else { return }
        let now = uptimeProvider()

        switch command.action {
        case .seek:
            if let posMs = command.positionMs {
                remoteAnchorPositionMs = posMs
                remoteAnchorUptime = now
                seekLockUntilUptime = now + config.seekLockDurationSeconds
                audioEngine.progressTracker.update(
                    currentTime: Double(posMs) / 1000.0,
                    duration: Double(remoteAnchorDurationMs) / 1000.0
                )
            }
            let seekThrottle = activeChannel == .ble ? max(config.seekThrottleSeconds, 0.250) : config.seekThrottleSeconds
            let elapsed = now - lastSeekSentUptime
            if elapsed < seekThrottle {
                pendingThrottledSeekCommand = command
                if seekThrottleFlushTask == nil {
                    let waitMs = max(10, Int(((seekThrottle - elapsed) * 1000.0).rounded(.up)))
                    seekThrottleFlushTask = Task { @MainActor [weak self] in
                        try? await Task.sleep(for: .milliseconds(waitMs))
                        guard let self, !Task.isCancelled else { return }
                        self.seekThrottleFlushTask = nil
                        guard let flushed = self.pendingThrottledSeekCommand else { return }
                        self.pendingThrottledSeekCommand = nil
                        self.sendRemoteCommand(flushed)
                    }
                }
                return
            }
            pendingThrottledSeekCommand = nil
            seekThrottleFlushTask?.cancel()
            seekThrottleFlushTask = nil
            lastSeekSentUptime = now
            seekLockUntilUptime = now + config.seekLockDurationSeconds

        case .setVolume, .adjustVolume:
            volumeLockUntilUptime = now + config.volumeLockDurationSeconds
            let volumeThrottle = activeChannel == .ble ? max(config.volumeThrottleSeconds, 0.150) : config.volumeThrottleSeconds
            let elapsed = now - lastVolumeSentUptime
            if elapsed < volumeThrottle {
                if command.action == .adjustVolume,
                   let pending = pendingThrottledVolumeCommand,
                   pending.action == .adjustVolume {
                    pendingThrottledVolumeCommand = CommandPayload.adjustVolume(
                        delta: (pending.delta ?? 0) + (command.delta ?? 0)
                    )
                } else {
                    pendingThrottledVolumeCommand = command
                }
                if volumeThrottleFlushTask == nil {
                    let waitMs = max(10, Int(((volumeThrottle - elapsed) * 1000.0).rounded(.up)))
                    volumeThrottleFlushTask = Task { @MainActor [weak self] in
                        try? await Task.sleep(for: .milliseconds(waitMs))
                        guard let self, !Task.isCancelled else { return }
                        self.volumeThrottleFlushTask = nil
                        guard let flushed = self.pendingThrottledVolumeCommand else { return }
                        self.pendingThrottledVolumeCommand = nil
                        self.sendRemoteCommand(flushed)
                    }
                }
                return
            }
            pendingThrottledVolumeCommand = nil
            volumeThrottleFlushTask?.cancel()
            volumeThrottleFlushTask = nil
            lastVolumeSentUptime = now

        default:
            break
        }

        Task { [weak self] in
            guard let self else { return }
            try? await self.sendEnvelope(payload: .command(command), to: peer.peerId)
        }
    }

    public func toggleLikeWithSync(track: YMTrack) async {
        if isRemoteControlled, let peer = connectedPeer {
            try? await sendEnvelope(
                payload: .command(.toggleLike(trackId: track.id, albumId: track.primaryAlbumId)),
                to: peer.peerId
            )
            return
        }
        await likesService.toggleLike(track: track)
        await broadcastStateIfOwner(includeQueueWindow: false)
    }

    public func startWaveWithSync() async {
        if isRemoteControlled, let peer = connectedPeer {
            let context = WaveContextDTO(from: YMWaveContext.myWaveDefault)
            try? await sendEnvelope(
                payload: .command(.startWave(context: context, vibe: currentWaveVibe)),
                to: peer.peerId
            )
            return
        }
        let vibe = YMWaveVibePreset(rawValue: currentWaveVibe) ?? .defaultWave
        let tracks = (try? await rotorService.startWave(context: .myWaveDefault, vibe: vibe)) ?? []
        guard !tracks.isEmpty else { return }
        audioEngine.activeWaveContext = .myWaveDefault
        audioEngine.activeWaveVibe = vibe
        audioEngine.isWaveMode = true
        audioEngine.setQueue(tracks, startingAt: 0)
        await broadcastStateIfOwner(includeQueueWindow: true)
    }

    // MARK: - Last Active Play Wins (Pure Reconnect Resolver)

    /// Resolves ownership conflict on reconnect according to FlowSync v1 Last Active Play Wins.
    public static func resolveReconnectOwner(
        localSnapshot: PlaybackStateSnapshot,
        remoteSnapshot: PlaybackStateSnapshot,
        localDeviceId: String,
        remoteDeviceId: String
    ) -> String {
        if localSnapshot.isPlaying && remoteSnapshot.isPlaying {
            let localPlayAt = localSnapshot.lastPlayActionAtMs ?? 0
            let remotePlayAt = remoteSnapshot.lastPlayActionAtMs ?? 0
            if localPlayAt != remotePlayAt {
                return remotePlayAt > localPlayAt ? remoteDeviceId : localDeviceId
            }
            return localDeviceId <= remoteDeviceId ? localDeviceId : remoteDeviceId
        }
        if remoteSnapshot.isPlaying && !localSnapshot.isPlaying {
            return remoteDeviceId
        }
        if localSnapshot.isPlaying && !remoteSnapshot.isPlaying {
            return localDeviceId
        }
        let localPlayAt = localSnapshot.lastPlayActionAtMs ?? 0
        let remotePlayAt = remoteSnapshot.lastPlayActionAtMs ?? 0
        if localPlayAt != remotePlayAt {
            return remotePlayAt > localPlayAt ? remoteDeviceId : localDeviceId
        }
        let localHasTrack = localSnapshot.currentTrack != nil
        let remoteHasTrack = remoteSnapshot.currentTrack != nil
        if localHasTrack != remoteHasTrack {
            return localHasTrack ? localDeviceId : remoteDeviceId
        }
        return localDeviceId <= remoteDeviceId ? localDeviceId : remoteDeviceId
    }

    /// Computes clock-skew-safe interpolated position using monotonic `systemUptime` + `rttMs / 2`.
    public static func computeCompensatedPositionMs(
        snapshotPositionMs: Int64,
        durationMs: Int64,
        isPlaying: Bool,
        rttMs: Double,
        elapsedSinceAnchorSeconds: TimeInterval = 0,
        playbackRate: Double = 1.0
    ) -> Int64 {
        let rttCompensationMs = isPlaying ? Int64((max(0, rttMs) / 2.0).rounded()) : 0
        let elapsedMs = isPlaying ? Int64((max(0, elapsedSinceAnchorSeconds) * 1000.0 * max(0, playbackRate)).rounded()) : 0
        let raw = snapshotPositionMs + rttCompensationMs + elapsedMs
        if durationMs > 0 {
            return min(durationMs, max(0, raw))
        }
        return max(0, raw)
    }

    // MARK: - Transport Event Processing

    private func startListeningTransportEvents() {
        eventListenerTask?.cancel()
        let stream = transport.events
        eventListenerTask = Task { @MainActor [weak self] in
            for await event in stream {
                guard let self, !Task.isCancelled else { break }
                await self.handleTransportEvent(event)
            }
        }
    }

    private func handleTransportEvent(_ event: FlowSyncTransportEvent) async {
        switch event {
        case .stateChanged(let state):
            self.transportState = state

        case .activeChannelChanged(_, let channel):
            self.activeChannel = channel

        case .bleStatusChanged(let status):
            self.bleStatus = status

        case .l2capAssetReceived(_, let meta, let data):
            await assetManager.handleIncomingL2capAsset(meta: meta, data: data)

        case .l2capAssetFailed(_, let requestId, let reason):
            await assetManager.handleIncomingL2capError(requestId: requestId, reason: reason)

        case .peerConnected(let peerId, let peerName, let capabilities):
            disconnectGraceTask?.cancel()
            disconnectGraceTask = nil
            remoteInactivityTask?.cancel()
            remoteInactivityTask = nil
            isPeerTemporarilyDisconnected = false
            isPeerSleeping = false
            awaitingReconnectResolution = true
            reconnectResolutionTimeoutTask?.cancel()
            reconnectResolutionTimeoutTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(3))
                guard let self, !Task.isCancelled else { return }
                self.awaitingReconnectResolution = false
                self.reconnectResolutionTimeoutTask = nil
            }
            revisionGuard.reset(to: 0)
            lastPublishedQueueVersion = -1
            lastPublishedQueueWindowRange = nil
            lastPublishedQueueTotalCount = -1
            connectedPeer = ConnectedPeerInfo(peerId: peerId, peerName: peerName, capabilities: capabilities)
            pairedPeers = await security.pairedPeers()
            await refreshSystemInfo()
            if isLocalOwner {
                await broadcastStateIfOwner(includeQueueWindow: true)
            }
            await sendSavedWavesSnapshot(to: peerId)
            await sendAudioPoolSnapshot(to: peerId)

        case .peerDisconnected(let peerId, _):
            handlePeerDisconnected(peerId: peerId)

        case .rttUpdated(_, let rttMs):
            self.rttMs = rttMs

        case .messageReceived(let peerId, let envelope):
            await handleIncomingEnvelope(envelope, from: peerId)

        case .pairingAttemptFailed(let reason):
            lastErrorMessage = "Ошибка сопряжения: \(reason)"

        case .authenticationRejected(_, let reason):
            lastErrorMessage = "Ошибка авторизации: \(reason)"
        }
    }

    private func handlePeerDisconnected(peerId: String?) {
        isPeerTemporarilyDisconnected = true
        disconnectGraceTask?.cancel()

        // Short drops < graceSeconds are ignored without disturbing playback or state.
        let graceSeconds = config.shortDisconnectGraceSeconds
        disconnectGraceTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(graceSeconds))
            guard let self, !Task.isCancelled else { return }

            self.connectedPeer = nil
            self.isPeerTemporarilyDisconnected = false
            self.isPeerSleeping = !self.pairedPeers.isEmpty
            self.pendingPeerAudioOutputAfterHandoff = nil
            self.awaitingReconnectResolution = false
            self.reconnectResolutionTimeoutTask?.cancel()
            self.reconnectResolutionTimeoutTask = nil
            self.updatePowerAssertions()

            if self.handoffState.isInProgress {
                let restoreId = self.pendingIncomingHandoff?.previousOwnerId ?? self.localDeviceId
                await self.abortIncomingPreparation(
                    reason: .peerDisconnected,
                    restoreOwnerId: restoreId,
                    message: "Соединение с телефоном потеряно",
                    notifyPeerId: nil
                )
                self.pendingOutgoingHandoff = nil
            }

            self.startRemoteLostInactivityTimer()
        }
    }

    private func startRemoteLostInactivityTimer() {
        remoteInactivityTask?.cancel()
        let minutes = pauseOnRemoteLostTimeoutMinutes
        guard minutes > 0, isRemoteControlled else { return }

        let delaySeconds = Double(minutes) * config.inactivityMinuteScaleSeconds
        remoteInactivityTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(delaySeconds))
            guard let self, !Task.isCancelled else { return }
            guard self.connectedPeer == nil, self.isRemoteControlled else { return }

            self.stopInterpolationLoop()
            self.remoteAnchorRate = 0
            if let last = self.lastRemoteSnapshot {
                let pausedSnapshot = PlaybackStateSnapshot(
                    activeOwnerId: last.activeOwnerId,
                    isPlaying: false,
                    isBuffering: false,
                    positionMs: self.remoteAnchorPositionMs,
                    durationMs: last.durationMs,
                    playbackRate: 0.0,
                    volume: last.volume,
                    isVolumeFixed: last.isVolumeFixed,
                    repeatMode: last.repeatMode,
                    isShuffled: last.isShuffled,
                    lastPlayActionAtMs: last.lastPlayActionAtMs,
                    audioOutputInfo: last.audioOutputInfo,
                    currentTrack: last.currentTrack,
                    queueVersion: last.queueVersion,
                    currentQueueIndex: last.currentQueueIndex,
                    totalQueueCount: last.totalQueueCount,
                    queueWindowStart: last.queueWindowStart,
                    queueWindow: nil,
                    rotorState: last.rotorState
                )
                self.lastRemoteSnapshot = pausedSnapshot
                self.audioEngine.applyRemoteSnapshot(
                    pausedSnapshot,
                    interpolatedPositionSeconds: Double(self.remoteAnchorPositionMs) / 1000.0
                )
            }
        }
    }

    // MARK: - Envelope Routing

    private func handleIncomingEnvelope(_ envelope: FlowSyncEnvelope, from peerId: String) async {
        switch envelope.payload {
        case .stateSync(let snapshot):
            await handleIncomingStateSync(snapshot, stateRevision: envelope.stateRevision, from: peerId)

        case .command(let command):
            await handleIncomingCommand(command, msgId: envelope.msgId, from: peerId)

        case .handoffPrepare(let prepare):
            await handleHandoffPrepare(prepare, from: peerId)

        case .handoffReady(let ready):
            await handleHandoffReady(ready, from: peerId)

        case .handoffCommit(let commit):
            await handleHandoffCommit(commit, from: peerId)

        case .handoffAbort(let abort):
            await handleHandoffAbort(abort)

        case .savedWavesSync(let wavesPayload):
            if let uid = localOwnerUid, !uid.isEmpty {
                savedWaveStore.mergeRemoteSync(wavesPayload, ownerUid: uid)
            } else if audioEngine === AudioPlayerEngine.shared {
                savedWaveStore.mergeRemoteSync(wavesPayload)
            }

        case .ack(let ack):
            if let replyTo = envelope.replyTo, let waiter = pendingAckWaiters.removeValue(forKey: replyTo) {
                waiter.resume(returning: ack)
            }

        case .audioPoolSync(let poolPayload):
            handleIncomingAudioPoolSync(poolPayload)

        case .error(let err):
            lastErrorMessage = err.message

        case .assetRequest(let req):
            Task { @MainActor [weak self] in
                await self?.handleIncomingAssetRequest(req, from: peerId)
            }

        case .assetResponse(let resp):
            await assetManager.handleIncomingAssetResponse(resp)

        case .ping, .pong, .pairRequest, .pairConfirm, .authChallenge, .authResponse, .authOk:
            break
        }
    }

    private func handleIncomingStateSync(
        _ snapshot: PlaybackStateSnapshot,
        stateRevision incomingRevision: Int64,
        from peerId: String
    ) async {
        guard revisionGuard.shouldAccept(stateRevision: incomingRevision) else {
            return
        }
        stateRevision = max(stateRevision, incomingRevision)

        if awaitingReconnectResolution {
            awaitingReconnectResolution = false
            reconnectResolutionTimeoutTask?.cancel()
            reconnectResolutionTimeoutTask = nil
            let localSnap = await buildCurrentSnapshot(includeQueueWindow: false)
            let winner = Self.resolveReconnectOwner(
                localSnapshot: localSnap,
                remoteSnapshot: snapshot,
                localDeviceId: localDeviceId,
                remoteDeviceId: peerId
            )

            if winner == localDeviceId {
                activeOwnerId = localDeviceId
                await rotorService.setRemoteControlled(false)
                audioEngine.setRemoteControlled(false)
                stopInterpolationLoop()
                await broadcastStateIfOwner(includeQueueWindow: true)
                return
            } else {
                activeOwnerId = peerId
                await rotorService.setRemoteControlled(true)
                audioEngine.setRemoteControlled(true)
            }
        }

        if snapshot.activeOwnerId != localDeviceId {
            activeOwnerId = snapshot.activeOwnerId.isEmpty ? peerId : snapshot.activeOwnerId
            await rotorService.setRemoteControlled(true)
            applyRemoteSnapshotWithClockCompensation(snapshot)
        }
    }

    private func applyRemoteSnapshotWithClockCompensation(_ snapshot: PlaybackStateSnapshot) {
        let effectiveSnapshot: PlaybackStateSnapshot
        if snapshot.queueWindow == nil,
           let cached = lastRemoteSnapshot,
           let cachedWindow = cached.queueWindow,
           !cachedWindow.isEmpty,
           (snapshot.queueVersion == cached.queueVersion ||
            (snapshot.currentTrack != nil && cachedWindow.contains(where: {
                OfflineTrackID.clean($0.id) == OfflineTrackID.clean(snapshot.currentTrack!.id)
            }))) {
            effectiveSnapshot = PlaybackStateSnapshot(
                activeOwnerId: snapshot.activeOwnerId,
                isPlaying: snapshot.isPlaying,
                isBuffering: snapshot.isBuffering,
                positionMs: snapshot.positionMs,
                durationMs: snapshot.durationMs,
                playbackRate: snapshot.playbackRate,
                volume: snapshot.volume,
                isVolumeFixed: snapshot.isVolumeFixed,
                repeatMode: snapshot.repeatMode,
                isShuffled: snapshot.isShuffled,
                lastPlayActionAtMs: snapshot.lastPlayActionAtMs,
                audioOutputInfo: snapshot.audioOutputInfo,
                currentTrack: snapshot.currentTrack,
                queueVersion: snapshot.queueVersion,
                currentQueueIndex: snapshot.currentQueueIndex,
                totalQueueCount: max(snapshot.totalQueueCount, cached.totalQueueCount),
                queueWindowStart: cached.queueWindowStart,
                queueWindow: cachedWindow,
                rotorState: snapshot.rotorState
            )
        } else {
            effectiveSnapshot = snapshot
        }

        let prevTrackId = lastRemoteSnapshot?.currentTrack.map { OfflineTrackID.clean($0.id) }
        lastRemoteSnapshot = effectiveSnapshot
        let nextTrack = effectiveSnapshot.currentTrack
        let nextTrackId = nextTrack.map { OfflineTrackID.clean($0.id) }
        if prevTrackId != nextTrackId {
            Task { [weak self] in
                await self?.assetManager.cancelStaleCoverRequests(exceptTrackId: nextTrackId)
            }
            if isRemoteControlled,
               let coverUri = nextTrack?.coverUri,
               !coverUri.isEmpty,
               ImagePipeline.shared.cachedImage(for: coverUri, size: .artwork) == nil {
                Task {
                    _ = await ImagePipeline.shared.image(for: coverUri, size: .artwork)
                }
            }
        }
        let now = uptimeProvider()
        let isSeekLocked = now < seekLockUntilUptime
        let isVolumeLocked = now < volumeLockUntilUptime

        let compensatedMs = Self.computeCompensatedPositionMs(
            snapshotPositionMs: effectiveSnapshot.positionMs,
            durationMs: effectiveSnapshot.durationMs,
            isPlaying: effectiveSnapshot.isPlaying,
            rttMs: rttMs
        )

        if !isSeekLocked {
            remoteAnchorPositionMs = compensatedMs
            remoteAnchorUptime = now
        }
        remoteAnchorRate = effectiveSnapshot.isPlaying ? max(0, effectiveSnapshot.playbackRate) : 0
        remoteAnchorDurationMs = effectiveSnapshot.durationMs

        let effectiveSeconds = Double(isSeekLocked ? remoteAnchorPositionMs : compensatedMs) / 1000.0
        audioEngine.applyRemoteSnapshot(
            effectiveSnapshot,
            interpolatedPositionSeconds: effectiveSeconds,
            preserveSeekPosition: isSeekLocked,
            preserveVolume: isVolumeLocked
        )

        if let rotor = effectiveSnapshot.rotorState {
            currentWaveVibe = rotor.vibe
            Task {
                await rotorService.applySyncDTO(rotor)
            }
        }

        if effectiveSnapshot.isPlaying {
            startInterpolationLoop()
        } else {
            stopInterpolationLoop()
        }
    }

    private func handleIncomingCommand(_ command: CommandPayload, msgId: String, from peerId: String) async {
        // `toggleLike` and `selectAudioOutput` can be handled across owner boundaries, while transport commands require Mac ownership.
        guard isLocalOwner || command.action == .toggleLike || command.action == .selectAudioOutput else {
            try? await sendEnvelope(
                replyTo: msgId,
                payload: .error(ErrorPayload(code: "NOT_OWNER", message: "Mac is currently in Remote Controller mode", recoverable: true)),
                to: peerId
            )
            return
        }

        markPlaybackOrCommandActivity()

        switch command.action {
        case .play:
            audioEngine.play()
        case .pause:
            audioEngine.pause()
        case .togglePlayPause:
            audioEngine.togglePlayPause()
        case .next:
            audioEngine.next()
        case .previous:
            audioEngine.previous()
        case .seek:
            let posSeconds = Double(max(0, command.positionMs ?? 0)) / 1000.0
            audioEngine.seek(to: posSeconds)
        case .setVolume:
            if let vol = command.volume {
                audioEngine.volume = vol
            }
        case .adjustVolume:
            if let delta = command.delta {
                audioEngine.volume = audioEngine.volume + delta
            }
        case .setRepeat:
            if let mode = command.repeatMode {
                audioEngine.setRepeatMode(mode)
            }
        case .toggleShuffle:
            audioEngine.toggleShuffle()
        case .playQueueIndex:
            if let index = command.index {
                audioEngine.playTrack(at: index)
            }
        case .removeQueueIndex:
            if let index = command.index {
                audioEngine.removeFromQueue(at: index)
            }
        case .moveQueueItem:
            if let fromIndex = command.fromIndex, let toIndex = command.toIndex {
                audioEngine.moveQueueItem(from: fromIndex, to: toIndex)
            }
        case .playTrackContext:
            if let tracks = command.tracks {
                let ymTracks = tracks.map { $0.toYMTrack() }
                audioEngine.isWaveMode = false
                audioEngine.setQueue(ymTracks, startingAt: command.startIndex ?? 0)
            }
        case .startWave:
            let context = command.context?.toYMWaveContext() ?? .myWaveDefault
            let vibeRaw = command.vibe ?? currentWaveVibe
            currentWaveVibe = vibeRaw
            let vibe = YMWaveVibePreset(rawValue: vibeRaw) ?? .defaultWave
            if let tracks = try? await rotorService.startWave(context: context, vibe: vibe), !tracks.isEmpty {
                audioEngine.activeWaveContext = context
                audioEngine.activeWaveVibe = vibe
                audioEngine.isWaveMode = true
                audioEngine.setQueue(tracks, startingAt: 0)
            }
        case .changeWaveVibe:
            let vibeRaw = command.vibe ?? currentWaveVibe
            currentWaveVibe = vibeRaw
            let vibe = YMWaveVibePreset(rawValue: vibeRaw) ?? .defaultWave
            if audioEngine.isWaveMode {
                let context = audioEngine.activeWaveContext
                if let tracks = try? await rotorService.startWave(context: context, vibe: vibe), !tracks.isEmpty {
                    audioEngine.activeWaveVibe = vibe
                    audioEngine.setQueue(tracks, startingAt: 0)
                }
            }
        case .waveTuning:
            if let signal = command.signal {
                audioEngine.applyWaveTuning(signal.toWaveTuningSignal())
            }
        case .toggleLike:
            if let trackId = command.trackId ?? audioEngine.currentTrack?.id {
                let knownTrack = audioEngine.queue.first(where: { $0.id == trackId }) ?? audioEngine.currentTrack
                await likesService.toggleLike(trackId: trackId, trackObject: knownTrack)
            }
        case .selectAudioOutput:
            await applyRemoteAudioOutputSelection(command)
        }

        try? await sendEnvelope(
            replyTo: msgId,
            payload: .ack(AckPayload(status: "ok", action: command.action.rawValue)),
            to: peerId
        )
        await broadcastStateIfOwner(includeQueueWindow: true)
    }

    // MARK: - Transactional Hand-off Handlers

    private func handleHandoffPrepare(_ prepare: HandoffPreparePayload, from peerId: String) async {
        await (transport as? CompositeFlowSyncTransport)?.closeL2capChannels()
        awaitingReconnectResolution = false
        reconnectResolutionTimeoutTask?.cancel()
        reconnectResolutionTimeoutTask = nil
        markPlaybackOrCommandActivity()
        // Case 1: Mac is Target (Android -> Mac)
        if prepare.targetOwnerId == localDeviceId {
            let previousOwner = prepare.snapshot?.activeOwnerId ?? peerId
            handoffState = .preparingIncoming(targetOwnerId: localDeviceId, fromPeerId: peerId)
            pendingIncomingHandoff = PendingIncomingContext(
                fromPeerId: peerId,
                previousOwnerId: previousOwner,
                prepare: prepare
            )
            scheduleHandoffTimeout(timeoutMs: prepare.timeoutMs, restoreOwnerId: previousOwner, peerId: peerId)
            _ = await runIncomingPreparationSteps(prepare: prepare, fromPeerId: peerId, sendReadyOnSuccess: true)
            return
        }

        // Case 2: Android initiated pull (Mac -> Android)
        let exactPosMs = Int64(max(0, audioEngine.livePlaybackTimeSeconds * 1000.0))
        let wasPlaying = audioEngine.isPlaying
        var snapshot = await buildCurrentSnapshot(includeQueueWindow: true)
        snapshot = PlaybackStateSnapshot(
            activeOwnerId: snapshot.activeOwnerId,
            isPlaying: wasPlaying,
            isBuffering: false,
            positionMs: exactPosMs,
            durationMs: snapshot.durationMs,
            playbackRate: wasPlaying ? 1.0 : 0.0,
            volume: snapshot.volume,
            isVolumeFixed: snapshot.isVolumeFixed,
            repeatMode: snapshot.repeatMode,
            isShuffled: snapshot.isShuffled,
            lastPlayActionAtMs: snapshot.lastPlayActionAtMs,
            audioOutputInfo: snapshot.audioOutputInfo,
            currentTrack: snapshot.currentTrack,
            queueVersion: snapshot.queueVersion,
            currentQueueIndex: snapshot.currentQueueIndex,
            totalQueueCount: snapshot.totalQueueCount,
            queueWindowStart: snapshot.queueWindowStart,
            queueWindow: snapshot.queueWindow,
            rotorState: snapshot.rotorState
        )

        let activeBT = await bluetoothController.connectedAudioDevice()
        let resolvedMac = prepare.headphoneMac ?? preferredHeadphoneMac ?? activeBT?.address
        let resolvedName = prepare.headphoneName ?? preferredHeadphoneName ?? activeBT?.name

        await rotorService.setRemoteControlled(true)
        await audioEngine.fadeOutAndPauseForHandoff(durationMs: 120)

        var bluetoothReleased: Bool? = nil
        var releasedHere = false
        if prepare.transferHeadphones && prepare.headphoneMode == .singlePointAuto {
            let releaseResult = await bluetoothController.releaseHeadphonesCleanly(
                macAddress: resolvedMac,
                mode: prepare.headphoneMode,
                autoManageBluetooth: autoManageBluetooth
            )
            bluetoothReleased = releaseResult.aclDisconnected
            releasedHere = true
            await refreshSystemInfo()
            await sendAudioPoolSnapshot(to: peerId)
        }

        pendingOutgoingHandoff = PendingOutgoingContext(
            targetPeerId: prepare.targetOwnerId,
            headphoneMac: resolvedMac,
            headphoneMode: prepare.headphoneMode,
            transferHeadphones: prepare.transferHeadphones,
            isPullToLocal: false,
            bluetoothAlreadyReleased: releasedHere
        )
        handoffState = .awaitingCommit(targetOwnerId: prepare.targetOwnerId, previousOwnerId: localDeviceId)
        scheduleHandoffTimeout(timeoutMs: prepare.timeoutMs, restoreOwnerId: localDeviceId, peerId: peerId)

        let canToggle = await bluetoothController.canToggleBluetoothPower
        let ready = HandoffReadyPayload(
            ready: true,
            preparedTrackId: snapshot.currentTrack?.id,
            preparedPositionMs: exactPosMs,
            canToggleBluetoothPower: canToggle,
            headphoneMac: resolvedMac,
            headphoneName: resolvedName,
            isPlaying: wasPlaying,
            snapshot: snapshot,
            bluetoothReleased: bluetoothReleased
        )
        try? await sendEnvelope(payload: .handoffReady(ready), to: peerId)
    }

    private func runIncomingPreparationSteps(
        prepare: HandoffPreparePayload,
        fromPeerId: String,
        sendReadyOnSuccess: Bool
    ) async -> Bool {
        let previousOwner = prepare.snapshot?.activeOwnerId ?? fromPeerId

        // 1. Preload stream URL / cache without interrupting playback
        if let trackDto = prepare.snapshot?.currentTrack {
            do {
                let posSeconds = Double(max(0, prepare.snapshot?.positionMs ?? 0)) / 1000.0
                _ = try await audioEngine.prepareForHandoff(track: trackDto.toYMTrack(), positionSeconds: posSeconds)
            } catch {
                await abortIncomingPreparation(
                    reason: .streamError,
                    restoreOwnerId: previousOwner,
                    message: "Не удалось предзагрузить аудиопоток: \(error.localizedDescription)",
                    notifyPeerId: fromPeerId
                )
                return false
            }
        }

        guard !Task.isCancelled, handoffState.isInProgress else { return false }

        // 2. Smart Bluetooth controller preparation (turn BT ON now; defer single-point openConnection until commit)
        suppressBtConnectForActiveHandoff = false
        let shouldPrepareBluetooth = prepare.headphoneMode != .speakersOnly &&
            (prepare.transferHeadphones || preferredHeadphoneMac != nil || (autoManageBluetooth && prepare.headphoneMode == .singlePointAuto))
        if shouldPrepareBluetooth {
            let btResult = await bluetoothController.prepareBluetoothForIncomingHandoff(
                macAddress: prepare.headphoneMac ?? preferredHeadphoneMac,
                headphoneName: prepare.headphoneName ?? preferredHeadphoneName,
                mode: prepare.headphoneMode,
                autoManageBluetooth: autoManageBluetooth,
                timeoutMs: prepare.timeoutMs
            )
            if case .failed(_, let message) = btResult {
                suppressBtConnectForActiveHandoff = true
                lastErrorMessage = "\(message) — воспроизведение продолжится через динамики Mac"
            }
        }

        guard !Task.isCancelled, handoffState.isInProgress else { return false }

        if sendReadyOnSuccess {
            handoffState = .awaitingCommit(targetOwnerId: localDeviceId, previousOwnerId: previousOwner)
            let canToggle = await bluetoothController.canToggleBluetoothPower
            let ready = HandoffReadyPayload(
                ready: true,
                preparedTrackId: prepare.snapshot?.currentTrack?.id,
                preparedPositionMs: prepare.snapshot?.positionMs ?? 0,
                canToggleBluetoothPower: canToggle
            )
            do {
                try await sendEnvelope(payload: .handoffReady(ready), to: fromPeerId)
            } catch {
                await abortIncomingPreparation(
                    reason: .peerDisconnected,
                    restoreOwnerId: previousOwner,
                    message: error.localizedDescription,
                    notifyPeerId: nil
                )
                return false
            }
        }
        return true
    }

    private func handleHandoffReady(_ ready: HandoffReadyPayload, from peerId: String) async {
        guard let outgoing = pendingOutgoingHandoff else { return }
        awaitingReconnectResolution = false
        reconnectResolutionTimeoutTask?.cancel()
        reconnectResolutionTimeoutTask = nil
        markPlaybackOrCommandActivity()

        guard ready.ready else {
            handoffTimeoutTask?.cancel()
            pendingOutgoingHandoff = nil
            pendingIncomingHandoff = nil
            audioEngine.discardPreparedHandoff()
            _ = await bluetoothController.restoreBluetoothAfterAbort(autoManageBluetooth: autoManageBluetooth)
            handoffState = .failed(reason: .streamError, message: "Целевое устройство не готово к handoff")
            lastErrorMessage = "Целевое устройство не готово к handoff"
            return
        }

        handoffTimeoutTask?.cancel()
        pendingOutgoingHandoff = nil

        // Subcase A: Mac initiated pull back to Mac (Phone -> Mac)
        if outgoing.isPullToLocal {
            let incoming = pendingIncomingHandoff
            pendingIncomingHandoff = nil

            let effectiveSnapshot = incoming?.prepare.snapshot ?? lastRemoteSnapshot ?? PlaybackStateSnapshot.empty(ownerId: localDeviceId)
            let exactPosMs = ready.preparedPositionMs > 0 ? ready.preparedPositionMs : effectiveSnapshot.positionMs
            let compensatedMs = Self.computeCompensatedPositionMs(
                snapshotPositionMs: exactPosMs,
                durationMs: effectiveSnapshot.durationMs,
                isPlaying: effectiveSnapshot.isPlaying,
                rttMs: rttMs
            )
            let wasPlaying = effectiveSnapshot.isPlaying

            if outgoing.transferHeadphones && outgoing.headphoneMode == .singlePointAuto && !suppressBtConnectForActiveHandoff {
                if ready.bluetoothReleased != true {
                    try? await Task.sleep(for: .milliseconds(1000))
                }
                let targetMac = outgoing.headphoneMac ?? incoming?.prepare.headphoneMac ?? preferredHeadphoneMac
                let targetName = incoming?.prepare.headphoneName ?? preferredHeadphoneName
                let btRes = await bluetoothController.connectHeadphonesAfterRelease(
                    macAddress: targetMac,
                    headphoneName: targetName,
                    mode: outgoing.headphoneMode,
                    autoManageBluetooth: autoManageBluetooth
                )
                if case .connected = btRes {
                    if audioEngine === AudioPlayerEngine.shared && AudioQualitySettings.shared.audioOutputDeviceUID.isEmpty {
                        _ = CoreAudioDeviceManager.shared.setDefaultOutputDevice(matchingBluetoothName: targetName)
                    }
                    await refreshSystemInfo()
                    await sendAudioPoolSnapshot(to: peerId)
                } else if case .failed(_, let message) = btRes {
                    lastErrorMessage = message
                }
                lastBtHandoffCompletedUptime = uptimeProvider()
            }
            suppressBtConnectForActiveHandoff = false
            seekThrottleFlushTask?.cancel()
            seekThrottleFlushTask = nil
            pendingThrottledSeekCommand = nil
            volumeThrottleFlushTask?.cancel()
            volumeThrottleFlushTask = nil
            pendingThrottledVolumeCommand = nil
            lastPublishedQueueVersion = -1
            lastPublishedQueueWindowRange = nil
            lastPublishedQueueTotalCount = -1

            activeOwnerId = localDeviceId
            stateRevision += 1
            revisionGuard.reset(to: stateRevision)
            stopInterpolationLoop()

            await rotorService.setRemoteControlled(false)
            if let rotorState = effectiveSnapshot.rotorState {
                currentWaveVibe = rotorState.vibe
                await rotorService.applySyncDTO(rotorState)
            }
            if audioEngine === AudioPlayerEngine.shared {
                WaveSessionController.shared.installAudioEngineHooks()
            }

            print("[FlowSync-BT] [\(Int64(uptimeProvider() * 1000.0)) ms] PLAYBACK_START | shouldPlay=\(wasPlaying) posMs=\(compensatedMs)")
            await audioEngine.commitPreparedHandoff(
                snapshot: effectiveSnapshot,
                exactPositionSeconds: Double(compensatedMs) / 1000.0,
                shouldPlay: wasPlaying,
                fadeInDurationMs: 150
            )

            let commit = HandoffCommitPayload(
                newOwnerId: localDeviceId,
                exactPositionMs: compensatedMs,
                wasPlaying: wasPlaying,
                snapshot: nil
            )
            try? await sendEnvelope(payload: .handoffCommit(commit), to: peerId)
            handoffState = .idle
            await broadcastStateIfOwner(includeQueueWindow: true)
            return
        }

        // Subcase B: Mac initiated push to Phone (Mac -> Android)
        let exactPosMs = Int64(max(0, audioEngine.livePlaybackTimeSeconds * 1000.0))
        let wasPlaying = audioEngine.isPlaying

        await rotorService.setRemoteControlled(true)
        await audioEngine.fadeOutAndPauseForHandoff(durationMs: 120)

        var bluetoothReleased: Bool? = nil
        if outgoing.transferHeadphones {
            let releaseResult = await bluetoothController.releaseHeadphonesCleanly(
                macAddress: outgoing.headphoneMac,
                mode: outgoing.headphoneMode,
                autoManageBluetooth: autoManageBluetooth
            )
            bluetoothReleased = releaseResult.aclDisconnected
            await refreshSystemInfo()
            await sendAudioPoolSnapshot(to: peerId)
            lastBtHandoffCompletedUptime = uptimeProvider()
        }

        activeOwnerId = outgoing.targetPeerId
        stateRevision += 1
        revisionGuard.reset(to: 0)

        var snapshot = await buildCurrentSnapshot(includeQueueWindow: true)
        snapshot = PlaybackStateSnapshot(
            activeOwnerId: outgoing.targetPeerId,
            isPlaying: wasPlaying,
            isBuffering: false,
            positionMs: exactPosMs,
            durationMs: snapshot.durationMs,
            playbackRate: wasPlaying ? 1.0 : 0.0,
            volume: snapshot.volume,
            isVolumeFixed: snapshot.isVolumeFixed,
            repeatMode: snapshot.repeatMode,
            isShuffled: snapshot.isShuffled,
            lastPlayActionAtMs: snapshot.lastPlayActionAtMs,
            audioOutputInfo: snapshot.audioOutputInfo,
            currentTrack: snapshot.currentTrack,
            queueVersion: snapshot.queueVersion,
            currentQueueIndex: snapshot.currentQueueIndex,
            totalQueueCount: snapshot.totalQueueCount,
            queueWindowStart: snapshot.queueWindowStart,
            queueWindow: snapshot.queueWindow,
            rotorState: snapshot.rotorState
        )

        let commit = HandoffCommitPayload(
            newOwnerId: outgoing.targetPeerId,
            exactPositionMs: exactPosMs,
            wasPlaying: wasPlaying,
            snapshot: snapshot,
            bluetoothReleased: bluetoothReleased
        )
        try? await sendEnvelope(payload: .handoffCommit(commit), to: peerId)
        handoffState = .idle
        if let pendingOutput = pendingPeerAudioOutputAfterHandoff {
            pendingPeerAudioOutputAfterHandoff = nil
            try? await sendEnvelope(payload: .command(pendingOutput), to: peerId)
        }

        lastRemoteSnapshot = snapshot
        remoteAnchorPositionMs = exactPosMs
        remoteAnchorUptime = uptimeProvider()
        remoteAnchorRate = wasPlaying ? 1.0 : 0.0
        remoteAnchorDurationMs = snapshot.durationMs
        audioEngine.applyRemoteSnapshot(snapshot, interpolatedPositionSeconds: Double(exactPosMs) / 1000.0)
        if wasPlaying {
            startInterpolationLoop()
        }
    }

    private func handleHandoffCommit(_ commit: HandoffCommitPayload, from peerId: String) async {
        handoffTimeoutTask?.cancel()
        awaitingReconnectResolution = false
        reconnectResolutionTimeoutTask?.cancel()
        reconnectResolutionTimeoutTask = nil
        markPlaybackOrCommandActivity()

        // Case 1: Mac becomes Owner (Android -> Mac)
        if commit.newOwnerId == localDeviceId {
            let incoming = pendingIncomingHandoff
            pendingIncomingHandoff = nil
            pendingOutgoingHandoff = nil

            let effectiveSnapshot = commit.snapshot ?? incoming?.prepare.snapshot ?? lastRemoteSnapshot ?? PlaybackStateSnapshot.empty(ownerId: localDeviceId)
            let compensatedMs = Self.computeCompensatedPositionMs(
                snapshotPositionMs: commit.exactPositionMs,
                durationMs: effectiveSnapshot.durationMs,
                isPlaying: commit.wasPlaying,
                rttMs: rttMs
            )

            if let prepare = incoming?.prepare,
               prepare.headphoneMode == .singlePointAuto &&
               !suppressBtConnectForActiveHandoff &&
                (prepare.transferHeadphones || preferredHeadphoneMac != nil || autoManageBluetooth) {
                if commit.bluetoothReleased != true {
                    try? await Task.sleep(for: .milliseconds(1000))
                }
                let targetMac = prepare.headphoneMac ?? preferredHeadphoneMac
                let targetName = prepare.headphoneName ?? preferredHeadphoneName
                let timeoutMs = prepare.timeoutMs
                let btRes = await bluetoothController.connectHeadphonesAfterRelease(
                    macAddress: targetMac,
                    headphoneName: targetName,
                    mode: prepare.headphoneMode,
                    autoManageBluetooth: autoManageBluetooth,
                    timeoutMs: timeoutMs
                )
                if case .connected = btRes {
                    if audioEngine === AudioPlayerEngine.shared && AudioQualitySettings.shared.audioOutputDeviceUID.isEmpty {
                        _ = CoreAudioDeviceManager.shared.setDefaultOutputDevice(matchingBluetoothName: targetName)
                    }
                    await refreshSystemInfo()
                    await sendAudioPoolSnapshot(to: peerId)
                } else if case .failed(_, let message) = btRes {
                    lastErrorMessage = "\(message) — воспроизведение продолжено на Mac"
                }
                lastBtHandoffCompletedUptime = uptimeProvider()
            }
            suppressBtConnectForActiveHandoff = false
            seekThrottleFlushTask?.cancel()
            seekThrottleFlushTask = nil
            pendingThrottledSeekCommand = nil
            volumeThrottleFlushTask?.cancel()
            volumeThrottleFlushTask = nil
            pendingThrottledVolumeCommand = nil
            lastPublishedQueueVersion = -1
            lastPublishedQueueWindowRange = nil
            lastPublishedQueueTotalCount = -1

            activeOwnerId = localDeviceId
            stateRevision += 1
            revisionGuard.reset(to: stateRevision)
            stopInterpolationLoop()

            await rotorService.setRemoteControlled(false)
            if let rotorState = effectiveSnapshot.rotorState {
                currentWaveVibe = rotorState.vibe
                await rotorService.applySyncDTO(rotorState)
            }
            if audioEngine === AudioPlayerEngine.shared {
                WaveSessionController.shared.installAudioEngineHooks()
            }

            print("[FlowSync-BT] [\(Int64(uptimeProvider() * 1000.0)) ms] PLAYBACK_START | shouldPlay=\(commit.wasPlaying) posMs=\(compensatedMs)")
            await audioEngine.commitPreparedHandoff(
                snapshot: effectiveSnapshot,
                exactPositionSeconds: Double(compensatedMs) / 1000.0,
                shouldPlay: commit.wasPlaying,
                fadeInDurationMs: 150
            )

            handoffState = .idle
            await broadcastStateIfOwner(includeQueueWindow: true)
            return
        }

        // Case 2: Peer becomes Owner (Mac -> Android pull commit)
        let outgoing = pendingOutgoingHandoff
        pendingOutgoingHandoff = nil
        pendingIncomingHandoff = nil

        if outgoing?.bluetoothAlreadyReleased != true {
            await rotorService.setRemoteControlled(true)
            await audioEngine.fadeOutAndPauseForHandoff(durationMs: 120)

            if let outgoing, outgoing.transferHeadphones {
                _ = await bluetoothController.releaseHeadphonesCleanly(
                    macAddress: outgoing.headphoneMac,
                    mode: outgoing.headphoneMode,
                    autoManageBluetooth: autoManageBluetooth
                )
                await refreshSystemInfo()
                await sendAudioPoolSnapshot(to: peerId)
            }
        }
        if outgoing?.transferHeadphones == true {
            lastBtHandoffCompletedUptime = uptimeProvider()
        }

        activeOwnerId = commit.newOwnerId
        stateRevision += 1
        revisionGuard.reset(to: 0)
        handoffState = .idle

        if let snap = commit.snapshot {
            applyRemoteSnapshotWithClockCompensation(snap)
        }
    }

    private func handleHandoffAbort(_ abort: HandoffAbortPayload) async {
        handoffTimeoutTask?.cancel()
        pendingOutgoingHandoff = nil
        pendingIncomingHandoff = nil
        pendingPeerAudioOutputAfterHandoff = nil
        suppressBtConnectForActiveHandoff = false
        audioEngine.discardPreparedHandoff()
        _ = await bluetoothController.restoreBluetoothAfterAbort(autoManageBluetooth: autoManageBluetooth)
        handoffState = .failed(reason: abort.reason, message: abort.message ?? abort.reason.rawValue)
        lastErrorMessage = abort.message ?? abort.reason.rawValue
        updatePowerAssertions()
    }

    private func abortIncomingPreparation(
        reason: HandoffAbortReason,
        restoreOwnerId: String,
        message: String,
        notifyPeerId: String?
    ) async {
        handoffTimeoutTask?.cancel()
        pendingIncomingHandoff = nil
        pendingOutgoingHandoff = nil
        pendingPeerAudioOutputAfterHandoff = nil
        suppressBtConnectForActiveHandoff = false
        audioEngine.discardPreparedHandoff()
        _ = await bluetoothController.restoreBluetoothAfterAbort(autoManageBluetooth: autoManageBluetooth)
        handoffState = .failed(reason: reason, message: message)
        lastErrorMessage = message
        updatePowerAssertions()

        if let notifyPeerId {
            let abortPayload = HandoffAbortPayload(reason: reason, restoreOwnerId: restoreOwnerId, message: message)
            try? await sendEnvelope(payload: .handoffAbort(abortPayload), to: notifyPeerId)
        }
    }

    private func scheduleHandoffTimeout(timeoutMs: Int, restoreOwnerId: String, peerId: String) {
        handoffTimeoutTask?.cancel()
        let clampedMs = max(500, timeoutMs)
        handoffTimeoutTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(clampedMs))
            guard let self, !Task.isCancelled else { return }
            guard self.handoffState.isInProgress else { return }

            await self.abortIncomingPreparation(
                reason: .timeout,
                restoreOwnerId: restoreOwnerId,
                message: "Превышено время ожидания handoff (\(clampedMs) мс)",
                notifyPeerId: peerId
            )
        }
    }

    // MARK: - Heartbeat & Interpolation Loops

    private func isBleNonCriticalTrafficPausedForHandoff() -> Bool {
        guard activeChannel == .ble else { return false }
        if handoffState.isInProgress { return true }
        return lastBtHandoffCompletedUptime > 0 && (uptimeProvider() - lastBtHandoffCompletedUptime) < 1.0
    }

    private func startHeartbeatLoop() {
        heartbeatTask?.cancel()
        let baseInterval = config.heartbeatIntervalSeconds
        guard baseInterval > 0 else { return }

        heartbeatTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                guard let self else { break }
                let interval = self.activeChannel == .ble ? max(baseInterval, 5.0) : baseInterval
                try? await Task.sleep(for: .seconds(interval))
                guard !Task.isCancelled else { break }
                if self.isLocalOwner,
                   self.audioEngine.isPlaying,
                   self.connectedPeer != nil,
                   !self.isBleNonCriticalTrafficPausedForHandoff() {
                    await self.broadcastStateIfOwner(includeQueueWindow: false)
                }
            }
        }
    }

    private func startInterpolationLoop() {
        guard interpolationTask == nil else { return }
        let intervalMs = max(50, config.interpolationIntervalMs)
        interpolationTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(intervalMs))
                guard let self, !Task.isCancelled else { break }
                guard self.isRemoteControlled, self.remoteAnchorRate > 0 else { break }

                let now = self.uptimeProvider()
                guard now >= self.seekLockUntilUptime else { continue }

                let elapsed = max(0, now - self.remoteAnchorUptime)
                let interpolatedMs = Self.computeCompensatedPositionMs(
                    snapshotPositionMs: self.remoteAnchorPositionMs,
                    durationMs: self.remoteAnchorDurationMs,
                    isPlaying: true,
                    rttMs: 0,
                    elapsedSinceAnchorSeconds: elapsed,
                    playbackRate: self.remoteAnchorRate
                )
                self.audioEngine.progressTracker.update(
                    currentTime: Double(interpolatedMs) / 1000.0,
                    duration: Double(self.remoteAnchorDurationMs) / 1000.0
                )
            }
        }
    }

    private func stopInterpolationLoop() {
        interpolationTask?.cancel()
        interpolationTask = nil
    }

    // MARK: - Snapshot & Envelope Helpers

    private func wireAudioEngineCallbacks() {
        audioEngine.onRemoteCommand = { [weak self] command in
            self?.sendRemoteCommand(command)
        }
        audioEngine.onLocalStateChanged = { [weak self] in
            guard let self else { return }
            if self.audioEngine.isPlaying {
                self.markPlaybackOrCommandActivity()
            } else {
                self.updatePowerAssertions()
            }
            Task { @MainActor in
                await self.broadcastStateIfOwner(includeQueueWindow: false)
            }
        }
        audioEngine.onPlaybackActivityChanged = { [weak self] _ in
            self?.markPlaybackOrCommandActivity()
        }
        savedWaveStore.onPresetsMutated = { [weak self] in
            guard let self, let peer = self.connectedPeer else { return }
            Task { @MainActor in
                await self.sendSavedWavesSnapshot(to: peer.peerId)
            }
        }
        #if canImport(AppKit)
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                await self?.handleSystemDidWake()
            }
        }
        NotificationCenter.default.addObserver(
            forName: NSWindow.didChangeOcclusionStateNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.isRemoteControlled, self.remoteAnchorRate > 0 else { return }
                let now = self.uptimeProvider()
                let elapsed = max(0, now - self.remoteAnchorUptime)
                let interpolatedMs = Self.computeCompensatedPositionMs(
                    snapshotPositionMs: self.remoteAnchorPositionMs,
                    durationMs: self.remoteAnchorDurationMs,
                    isPlaying: true,
                    rttMs: 0,
                    elapsedSinceAnchorSeconds: elapsed,
                    playbackRate: self.remoteAnchorRate
                )
                self.audioEngine.progressTracker.update(
                    currentTime: Double(interpolatedMs) / 1000.0,
                    duration: Double(self.remoteAnchorDurationMs) / 1000.0
                )
            }
        }
        #endif
    }

    // MARK: - App Nap & Sleep Power Assertions

    private static let playbackSleepGraceSeconds: TimeInterval = 45.0

    private func handleSystemDidWake() async {
        guard isEnabled else { return }
        if !isStarted {
            await start()
            return
        }
        let needsRestart: Bool
        switch transportState {
        case .failed, .stopped:
            needsRestart = true
        case .starting, .listening, .connected:
            needsRestart = false
        }
        if needsRestart {
            await transport.stop()
            do {
                try await transport.start()
            } catch {
                lastErrorMessage = error.localizedDescription
                transportState = .failed(error.localizedDescription)
            }
        } else if let composite = transport as? CompositeFlowSyncTransport {
            await composite.ensureBonjourRefreshed()
        } else if let server = transport as? FlowSyncServer {
            await server.ensureBonjourRefreshed()
        }
        updatePowerAssertions()
    }

    private func markPlaybackOrCommandActivity() {
        lastPlaybackOrCommandUptime = uptimeProvider()
        updatePowerAssertions()
    }

    private func updatePowerAssertions() {
        if isStarted && !pairedPeers.isEmpty {
            beginAppNapActivityIfNeeded()
        } else {
            releaseAppNapActivityIfNeeded()
        }

        let now = uptimeProvider()
        let elapsedSinceActivity = lastPlaybackOrCommandUptime > 0 ? max(0, now - lastPlaybackOrCommandUptime) : .infinity
        let withinGrace = elapsedSinceActivity < Self.playbackSleepGraceSeconds
        let shouldPreventIdleSleep = isStarted && (
            handoffState.isInProgress ||
            (isLocalOwner && audioEngine.isPlaying) ||
            withinGrace
        )

        if shouldPreventIdleSleep {
            beginPlaybackSleepActivityIfNeeded()
            if !handoffState.isInProgress && !(isLocalOwner && audioEngine.isPlaying) {
                let remaining = max(0.5, Self.playbackSleepGraceSeconds - elapsedSinceActivity)
                playbackSleepGraceTask?.cancel()
                playbackSleepGraceTask = Task { @MainActor [weak self] in
                    try? await Task.sleep(for: .seconds(remaining))
                    guard let self, !Task.isCancelled else { return }
                    self.playbackSleepGraceTask = nil
                    self.updatePowerAssertions()
                }
            } else {
                playbackSleepGraceTask?.cancel()
                playbackSleepGraceTask = nil
            }
        } else {
            playbackSleepGraceTask?.cancel()
            playbackSleepGraceTask = nil
            releasePlaybackSleepActivityIfNeeded()
        }
    }

    private func beginAppNapActivityIfNeeded() {
        guard syncActivityToken == nil else { return }
        syncActivityToken = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiatedAllowingIdleSystemSleep, .latencyCritical],
            reason: "FlowSync standby LAN listener & App Nap guard"
        )
    }

    private func releaseAppNapActivityIfNeeded() {
        if let token = syncActivityToken {
            ProcessInfo.processInfo.endActivity(token)
            syncActivityToken = nil
        }
    }

    private func beginPlaybackSleepActivityIfNeeded() {
        guard playbackSleepActivityToken == nil else { return }
        playbackSleepActivityToken = ProcessInfo.processInfo.beginActivity(
            options: [.idleSystemSleepDisabled, .userInitiated, .latencyCritical],
            reason: "FlowSync active playback, handoff, or remote command grace"
        )
    }

    private func releasePlaybackSleepActivityIfNeeded() {
        if let token = playbackSleepActivityToken {
            ProcessInfo.processInfo.endActivity(token)
            playbackSleepActivityToken = nil
        }
    }

    // MARK: - Saved Waves Sync & Shared Audio Pool

    public func sendSavedWavesSnapshot(to peerId: String) async {
        if isBleNonCriticalTrafficPausedForHandoff() { return }
        let resolvedUid: String? = localOwnerUid ?? (audioEngine === AudioPlayerEngine.shared ? nil : "")
        if let resolvedUid, resolvedUid.isEmpty {
            return
        }
        let payload = savedWaveStore.exportSyncPayload(ownerUid: resolvedUid)
        try? await sendEnvelope(payload: .savedWavesSync(payload), to: peerId)
    }

    public func sendAudioPoolSnapshot(to peerId: String) async {
        let localDevices = buildLocalSharedAudioDevices()
        let payload = AudioPoolSyncPayload(
            devices: localDevices,
            selectedHeadphoneMac: preferredHeadphoneMac,
            selectedHeadphoneName: preferredHeadphoneName
        )
        try? await sendEnvelope(payload: .audioPoolSync(payload), to: peerId)
    }

    private func handleIncomingAudioPoolSync(_ payload: AudioPoolSyncPayload) {
        self.remoteAudioDevices = payload.devices
        if let remoteMac = payload.selectedHeadphoneMac, !remoteMac.isEmpty, preferredHeadphoneMac == nil {
            self.preferredHeadphoneMac = remoteMac
            self.preferredHeadphoneName = payload.selectedHeadphoneName
        }
        rebuildSharedAudioPool()
    }

    private func buildLocalSharedAudioDevices() -> [SharedAudioDeviceDTO] {
        var result: [SharedAudioDeviceDTO] = []
        var seenMacs = Set<String>()
        let normalizedPref = preferredHeadphoneMac.map(MacBluetoothHandoffController.normalizeMacAddress)

        for bt in pairedAudioDevices {
            let normMac = MacBluetoothHandoffController.normalizeMacAddress(bt.address)
            seenMacs.insert(normMac)
            let isSelected = (normalizedPref != nil && normalizedPref == normMac) ||
                (normalizedPref == nil && bt.isConnected)
            result.append(SharedAudioDeviceDTO(
                id: "bt:\(normMac)",
                name: bt.name,
                transport: .bluetooth,
                hostPlatform: "macos",
                bluetoothMac: normMac,
                systemDeviceId: bt.address,
                isConnectedOnMac: bt.isConnected,
                isConnectedOnAndroid: false,
                isSelected: isSelected
            ))
        }

        if audioEngine === AudioPlayerEngine.shared {
            CoreAudioDeviceManager.shared.refreshDevices()
            for dev in CoreAudioDeviceManager.shared.outputDevices where dev.transport != .bluetooth {
                result.append(SharedAudioDeviceDTO(
                    id: "mac:\(dev.uid)",
                    name: dev.name,
                    transport: AudioTransportKindDTO(from: dev.transport),
                    hostPlatform: "macos",
                    bluetoothMac: nil,
                    systemDeviceId: dev.uid,
                    isConnectedOnMac: dev.isDefaultOutput,
                    isConnectedOnAndroid: false,
                    isSelected: dev.isDefaultOutput && AudioQualitySettings.shared.audioOutputDeviceUID == dev.uid
                ))
            }
        }
        return result
    }

    public func rebuildSharedAudioPool() {
        let localDevices = buildLocalSharedAudioDevices()
        var mergedBT: [String: SharedAudioDeviceDTO] = [:]
        var nonBT: [SharedAudioDeviceDTO] = []
        let normalizedPref = preferredHeadphoneMac.map(MacBluetoothHandoffController.normalizeMacAddress)

        func mergeBluetooth(_ item: SharedAudioDeviceDTO) {
            let key = item.bluetoothMac.map(MacBluetoothHandoffController.normalizeMacAddress)
                ?? item.name.lowercased()
            if let existing = mergedBT[key] {
                let mac = existing.bluetoothMac ?? item.bluetoothMac
                let isSelected = (normalizedPref != nil && mac.map(MacBluetoothHandoffController.normalizeMacAddress) == normalizedPref)
                    || existing.isSelected || item.isSelected
                mergedBT[key] = SharedAudioDeviceDTO(
                    id: existing.bluetoothMac != nil ? "bt:\(MacBluetoothHandoffController.normalizeMacAddress(existing.bluetoothMac!))" : existing.id,
                    name: existing.name.count >= item.name.count ? existing.name : item.name,
                    transport: .bluetooth,
                    hostPlatform: "both",
                    bluetoothMac: mac,
                    systemDeviceId: existing.systemDeviceId ?? item.systemDeviceId,
                    isConnectedOnMac: existing.isConnectedOnMac || item.isConnectedOnMac,
                    isConnectedOnAndroid: existing.isConnectedOnAndroid || item.isConnectedOnAndroid,
                    isSelected: isSelected
                )
            } else {
                mergedBT[key] = item
            }
        }

        for item in localDevices {
            if item.transport == .bluetooth {
                mergeBluetooth(item)
            } else {
                nonBT.append(item)
            }
        }
        for item in remoteAudioDevices {
            if item.transport == .bluetooth {
                mergeBluetooth(item)
            } else {
                nonBT.append(item)
            }
        }

        let btSorted = mergedBT.values.sorted { lhs, rhs in
            if lhs.isConnectedOnMac != rhs.isConnectedOnMac { return lhs.isConnectedOnMac }
            if lhs.isConnectedOnAndroid != rhs.isConnectedOnAndroid { return lhs.isConnectedOnAndroid }
            return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
        }
        let nonBTSorted = nonBT.sorted { lhs, rhs in
            if lhs.hostPlatform != rhs.hostPlatform { return lhs.hostPlatform < rhs.hostPlatform }
            return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
        }
        sharedAudioPool = btSorted + nonBTSorted
    }

    public func selectSharedAudioDevice(_ device: SharedAudioDeviceDTO) async {
        if device.transport == .bluetooth {
            let mac = device.bluetoothMac
            preferredHeadphoneMac = mac
            preferredHeadphoneName = device.name
            rebuildSharedAudioPool()

            let effectiveMode: HeadphoneMode = headphoneMode == .speakersOnly ? .singlePointAuto : headphoneMode
            if let peer = connectedPeer {
                let cmd = CommandPayload.selectAudioOutput(
                    deviceId: device.id,
                    headphoneMac: mac,
                    headphoneName: device.name,
                    targetPlatform: isLocalOwner ? "macos" : "android"
                )
                if isLocalOwner && effectiveMode == .singlePointAuto && device.isConnectedOnAndroid {
                    _ = await sendEnvelopeAndAwaitAck(payload: .command(cmd), to: peer.peerId, timeoutMs: 4000)
                } else {
                    try? await sendEnvelope(payload: .command(cmd), to: peer.peerId)
                }
                await sendAudioPoolSnapshot(to: peer.peerId)
            }

            if isLocalOwner {
                let res = await bluetoothController.connectHeadphonesAfterRelease(
                    macAddress: mac,
                    headphoneName: device.name,
                    mode: effectiveMode,
                    autoManageBluetooth: autoManageBluetooth
                )
                lastBtHandoffCompletedUptime = uptimeProvider()
                if case .connected = res {
                    if audioEngine === AudioPlayerEngine.shared {
                        AudioQualitySettings.shared.audioOutputDeviceUID = ""
                        _ = CoreAudioDeviceManager.shared.setDefaultOutputDevice(matchingBluetoothName: device.name)
                    }
                    await refreshSystemInfo()
                    if let peer = connectedPeer {
                        await sendAudioPoolSnapshot(to: peer.peerId)
                        await broadcastStateIfOwner(includeQueueWindow: false)
                    }
                } else if case .failed(_, let message) = res {
                    lastErrorMessage = message
                }
            }
            return
        }

        if device.hostPlatform == "macos" {
            if audioEngine === AudioPlayerEngine.shared, let uid = device.systemDeviceId {
                AudioQualitySettings.shared.audioOutputDeviceUID = uid
                _ = CoreAudioDeviceManager.shared.setDefaultOutputDevice(uid: uid)
                NotificationCenter.default.post(name: .ymAudioOutputSettingsDidChange, object: nil)
            }
            if isRemoteControlled, connectedPeer != nil {
                headphoneMode = .speakersOnly
                await initiateHandoffToLocal()
            } else {
                await refreshSystemInfo()
                if let peer = connectedPeer {
                    await sendAudioPoolSnapshot(to: peer.peerId)
                    await broadcastStateIfOwner(includeQueueWindow: false)
                }
            }
            return
        }

        if device.hostPlatform == "android" {
            let cmd = CommandPayload.selectAudioOutput(
                deviceId: device.systemDeviceId ?? device.id,
                headphoneMac: nil,
                headphoneName: device.name,
                targetPlatform: "android"
            )
            if isLocalOwner, connectedPeer != nil {
                headphoneMode = .speakersOnly
                pendingPeerAudioOutputAfterHandoff = cmd
                await initiateHandoffToPeer()
            } else if let peer = connectedPeer {
                try? await sendEnvelope(payload: .command(cmd), to: peer.peerId)
            }
        }
    }

    private func applyRemoteAudioOutputSelection(_ command: CommandPayload) async {
        if let mac = command.headphoneMac, !mac.isEmpty {
            preferredHeadphoneMac = mac
            preferredHeadphoneName = command.headphoneName
            rebuildSharedAudioPool()
            if command.targetPlatform == "android" && !isLocalOwner {
                // Android became owner of these BT headphones; drain audio and cleanly release from Mac before Ack.
                if audioEngine.isPlaying {
                    await audioEngine.fadeOutAndPauseForHandoff(durationMs: 120)
                }
                _ = await bluetoothController.releaseHeadphonesCleanly(
                    macAddress: mac,
                    mode: headphoneMode,
                    autoManageBluetooth: autoManageBluetooth
                )
            } else if isLocalOwner {
                let res = await bluetoothController.connectHeadphonesAfterRelease(
                    macAddress: mac,
                    headphoneName: command.headphoneName,
                    mode: headphoneMode == .speakersOnly ? .singlePointAuto : headphoneMode,
                    autoManageBluetooth: autoManageBluetooth
                )
                if case .connected = res, audioEngine === AudioPlayerEngine.shared, AudioQualitySettings.shared.audioOutputDeviceUID.isEmpty {
                    _ = CoreAudioDeviceManager.shared.setDefaultOutputDevice(matchingBluetoothName: command.headphoneName)
                }
            }
            await refreshSystemInfo()
            if let peer = connectedPeer {
                await sendAudioPoolSnapshot(to: peer.peerId)
            }
            return
        }

        if isLocalOwner, command.targetPlatform == "macos", let uid = command.deviceId {
            let cleanUid = uid.hasPrefix("mac:") ? String(uid.dropFirst(4)) : uid
            AudioQualitySettings.shared.audioOutputDeviceUID = cleanUid
            _ = CoreAudioDeviceManager.shared.setDefaultOutputDevice(uid: cleanUid)
            NotificationCenter.default.post(name: .ymAudioOutputSettingsDidChange, object: nil)
            await refreshSystemInfo()
            if let peer = connectedPeer {
                await sendAudioPoolSnapshot(to: peer.peerId)
            }
        }
    }

    public func buildCurrentSnapshot(includeQueueWindow: Bool) async -> PlaybackStateSnapshot {
        let owner = activeOwnerId.isEmpty ? localDeviceId : activeOwnerId
        let effectiveVibe = audioEngine.isWaveMode ? audioEngine.activeWaveVibe.rawValue : currentWaveVibe
        let rotorDTO = await rotorService.exportSyncDTO(
            isWaveActive: audioEngine.isWaveMode,
            vibe: effectiveVibe
        )
        let queueCount = audioEngine.queue.count
        let clampedIdx = queueCount > 0 ? max(0, min(audioEngine.currentIndex, queueCount - 1)) : 0
        let shiftedOutsideWindow: Bool = {
            guard !audioEngine.isRemoteControlled, queueCount > 0 else { return false }
            guard let range = lastPublishedQueueWindowRange else { return true }
            if lastPublishedQueueTotalCount != queueCount { return true }
            let nearStart = clampedIdx < range.lowerBound + 1 && range.lowerBound > 0
            let nearEnd = clampedIdx + 5 > range.upperBound && range.upperBound < queueCount - 1
            return nearStart || nearEnd || !range.contains(clampedIdx)
        }()
        let shouldIncludeWindow = includeQueueWindow || (audioEngine.queueVersion != lastPublishedQueueVersion) || shiftedOutsideWindow
        let winBack = activeChannel == .ble ? FlowSyncConstants.bleQueueWindowBack : FlowSyncConstants.queueWindowBack
        let winAhead = activeChannel == .ble ? FlowSyncConstants.bleQueueWindowAhead : FlowSyncConstants.queueWindowAhead
        let snapshot = audioEngine.buildPlaybackSnapshot(
            ownerId: owner,
            likedTrackIds: likesService.likedTrackIds,
            rotorState: rotorDTO,
            includeQueueWindow: shouldIncludeWindow,
            queueWindowBack: winBack,
            queueWindowAhead: winAhead
        )
        if shouldIncludeWindow {
            lastPublishedQueueVersion = audioEngine.queueVersion
            lastPublishedQueueTotalCount = snapshot.totalQueueCount
            if let window = snapshot.queueWindow, !window.isEmpty {
                let end = snapshot.queueWindowStart + window.count - 1
                lastPublishedQueueWindowRange = snapshot.queueWindowStart...end
            } else {
                lastPublishedQueueWindowRange = nil
            }
        }
        return snapshot
    }

    public func broadcastStateIfOwner(includeQueueWindow: Bool = false) async {
        guard isLocalOwner, let peer = connectedPeer else { return }
        let snapshot = await buildCurrentSnapshot(includeQueueWindow: includeQueueWindow)
        stateRevision += 1
        try? await sendEnvelope(payload: .stateSync(snapshot), to: peer.peerId)
    }

    private func sendEnvelope(
        replyTo: String? = nil,
        payload: FlowSyncPayload,
        to peerId: String
    ) async throws {
        _ = try await sendEnvelopeReturningId(replyTo: replyTo, payload: payload, to: peerId)
    }

    private func sendEnvelopeReturningId(
        replyTo: String? = nil,
        payload: FlowSyncPayload,
        to peerId: String
    ) async throws -> String {
        if localDeviceId.isEmpty {
            localDeviceId = await security.localDeviceId()
        }
        let envelope = FlowSyncEnvelope(
            replyTo: replyTo,
            senderId: localDeviceId,
            stateRevision: stateRevision,
            sentAtMs: epochMsProvider(),
            payload: payload
        )
        if let composite = transport as? CompositeFlowSyncTransport {
            await composite.updateStateRevision(stateRevision)
        } else if let server = transport as? FlowSyncServer {
            await server.updateStateRevision(stateRevision)
        }
        try await transport.send(envelope, to: peerId)
        return envelope.msgId
    }

    private func sendEnvelopeAndAwaitAck(
        payload: FlowSyncPayload,
        to peerId: String,
        timeoutMs: Int = 4000
    ) async -> AckPayload? {
        guard let msgId = try? await sendEnvelopeReturningId(payload: payload, to: peerId) else {
            return nil
        }
        return await withCheckedContinuation { continuation in
            pendingAckWaiters[msgId] = continuation
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(max(100, timeoutMs)))
                guard let self else { return }
                if let waiter = self.pendingAckWaiters.removeValue(forKey: msgId) {
                    waiter.resume(returning: nil)
                }
            }
        }
    }
}
