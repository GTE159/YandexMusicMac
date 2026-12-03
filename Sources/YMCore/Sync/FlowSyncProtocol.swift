import Foundation

// MARK: - Protocol Constants

public enum FlowSyncConstants {
    public static let protocolVersion: Int = 1
    public static let defaultServerPort: UInt16 = 47821
    public static let serviceType: String = "_flowsync._tcp"
    public static let bonjourServiceType: String = "_flowsync._tcp."
    public static let pinTTLSeconds: TimeInterval = 120
    public static let queueWindowBack: Int = 5
    public static let queueWindowAhead: Int = 25
    public static let maxExcludedTrackIds: Int = 30
    public static let maxRecentSeenTrackIds: Int = 100
    public static let closeCodeUnauthorized: UInt16 = 4001
    public static let closeCodeAccountMismatch: UInt16 = 4002
    public static let closeCodeAuthTimeout: UInt16 = 4003

    // FlowSync v2 BLE GATT UUIDs
    public static let bleServiceUUID: String = "F1050001-464C-4F57-5359-4E4356320000"
    public static let bleRxCharacteristicUUID: String = "F1050002-464C-4F57-5359-4E4356320000"
    public static let bleTxCharacteristicUUID: String = "F1050003-464C-4F57-5359-4E4356320000"
    public static let bleInfoCharacteristicUUID: String = "F1050004-464C-4F57-5359-4E4356320000"
    public static let bleQueueWindowBack: Int = 2
    public static let bleQueueWindowAhead: Int = 10
}

public enum FlowSyncChannelKind: String, Codable, Sendable, CaseIterable {
    case none
    case lan
    case ble
}

public enum FlowSyncTransportMode: String, Codable, Sendable, CaseIterable {
    case auto
    case lanOnly
    case bleOnly
}

// MARK: - Message Envelope & Types

public enum FlowSyncMessageType: String, Codable, Sendable, CaseIterable {
    case pairRequest = "pair_request"
    case pairConfirm = "pair_confirm"
    case authChallenge = "auth_challenge"
    case authResponse = "auth_response"
    case authOk = "auth_ok"
    case stateSync = "state_sync"
    case command = "command"
    case handoffPrepare = "handoff_prepare"
    case handoffReady = "handoff_ready"
    case handoffCommit = "handoff_commit"
    case handoffAbort = "handoff_abort"
    case savedWavesSync = "saved_waves_sync"
    case audioPoolSync = "audio_pool_sync"
    case ping = "ping"
    case pong = "pong"
    case ack = "ack"
    case error = "error"
    case assetRequest = "asset_request"
    case assetResponse = "asset_response"
}

public enum FlowSyncPayload: Sendable, Equatable {
    case pairRequest(PairRequestPayload)
    case pairConfirm(PairConfirmPayload)
    case authChallenge(AuthChallengePayload)
    case authResponse(AuthResponsePayload)
    case authOk(AuthOkPayload)
    case stateSync(PlaybackStateSnapshot)
    case command(CommandPayload)
    case handoffPrepare(HandoffPreparePayload)
    case handoffReady(HandoffReadyPayload)
    case handoffCommit(HandoffCommitPayload)
    case handoffAbort(HandoffAbortPayload)
    case savedWavesSync(SavedWavesSyncPayload)
    case audioPoolSync(AudioPoolSyncPayload)
    case ping(PingPayload)
    case pong(PongPayload)
    case ack(AckPayload)
    case error(ErrorPayload)
    case assetRequest(AssetRequestPayload)
    case assetResponse(AssetResponsePayload)

    public var messageType: FlowSyncMessageType {
        switch self {
        case .pairRequest: return .pairRequest
        case .pairConfirm: return .pairConfirm
        case .authChallenge: return .authChallenge
        case .authResponse: return .authResponse
        case .authOk: return .authOk
        case .stateSync: return .stateSync
        case .command: return .command
        case .handoffPrepare: return .handoffPrepare
        case .handoffReady: return .handoffReady
        case .handoffCommit: return .handoffCommit
        case .handoffAbort: return .handoffAbort
        case .savedWavesSync: return .savedWavesSync
        case .audioPoolSync: return .audioPoolSync
        case .ping: return .ping
        case .pong: return .pong
        case .ack: return .ack
        case .error: return .error
        case .assetRequest: return .assetRequest
        case .assetResponse: return .assetResponse
        }
    }
}

public struct FlowSyncEnvelope: Codable, Sendable, Equatable {
    public let v: Int
    public let type: FlowSyncMessageType
    public let msgId: String
    public let replyTo: String?
    public let senderId: String
    public let stateRevision: Int64
    public let sentAtMs: Int64
    public let payload: FlowSyncPayload

    public init(
        v: Int = FlowSyncConstants.protocolVersion,
        msgId: String = UUID().uuidString,
        replyTo: String? = nil,
        senderId: String,
        stateRevision: Int64 = 0,
        sentAtMs: Int64 = Int64(Date().timeIntervalSince1970 * 1000),
        payload: FlowSyncPayload
    ) {
        self.v = v
        self.type = payload.messageType
        self.msgId = msgId
        self.replyTo = replyTo
        self.senderId = senderId
        self.stateRevision = stateRevision
        self.sentAtMs = sentAtMs
        self.payload = payload
    }

    enum CodingKeys: String, CodingKey {
        case v
        case type
        case msgId
        case replyTo
        case senderId
        case stateRevision
        case sentAtMs
        case payload
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.v = try container.decode(Int.self, forKey: .v)
        self.type = try container.decode(FlowSyncMessageType.self, forKey: .type)
        self.msgId = try container.decode(String.self, forKey: .msgId)
        self.replyTo = try container.decodeIfPresent(String.self, forKey: .replyTo)
        self.senderId = try container.decode(String.self, forKey: .senderId)
        self.stateRevision = try container.decode(Int64.self, forKey: .stateRevision)
        self.sentAtMs = try container.decode(Int64.self, forKey: .sentAtMs)

        switch type {
        case .pairRequest:
            self.payload = .pairRequest(try container.decode(PairRequestPayload.self, forKey: .payload))
        case .pairConfirm:
            self.payload = .pairConfirm(try container.decode(PairConfirmPayload.self, forKey: .payload))
        case .authChallenge:
            self.payload = .authChallenge(try container.decode(AuthChallengePayload.self, forKey: .payload))
        case .authResponse:
            self.payload = .authResponse(try container.decode(AuthResponsePayload.self, forKey: .payload))
        case .authOk:
            self.payload = .authOk(try container.decode(AuthOkPayload.self, forKey: .payload))
        case .stateSync:
            self.payload = .stateSync(try container.decode(PlaybackStateSnapshot.self, forKey: .payload))
        case .command:
            self.payload = .command(try container.decode(CommandPayload.self, forKey: .payload))
        case .handoffPrepare:
            self.payload = .handoffPrepare(try container.decode(HandoffPreparePayload.self, forKey: .payload))
        case .handoffReady:
            self.payload = .handoffReady(try container.decode(HandoffReadyPayload.self, forKey: .payload))
        case .handoffCommit:
            self.payload = .handoffCommit(try container.decode(HandoffCommitPayload.self, forKey: .payload))
        case .handoffAbort:
            self.payload = .handoffAbort(try container.decode(HandoffAbortPayload.self, forKey: .payload))
        case .savedWavesSync:
            self.payload = .savedWavesSync(try container.decode(SavedWavesSyncPayload.self, forKey: .payload))
        case .audioPoolSync:
            self.payload = .audioPoolSync(try container.decode(AudioPoolSyncPayload.self, forKey: .payload))
        case .ping:
            self.payload = .ping(try container.decode(PingPayload.self, forKey: .payload))
        case .pong:
            self.payload = .pong(try container.decode(PongPayload.self, forKey: .payload))
        case .ack:
            self.payload = .ack(try container.decode(AckPayload.self, forKey: .payload))
        case .error:
            self.payload = .error(try container.decode(ErrorPayload.self, forKey: .payload))
        case .assetRequest:
            self.payload = .assetRequest(try container.decode(AssetRequestPayload.self, forKey: .payload))
        case .assetResponse:
            self.payload = .assetResponse(try container.decode(AssetResponsePayload.self, forKey: .payload))
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(v, forKey: .v)
        try container.encode(type, forKey: .type)
        try container.encode(msgId, forKey: .msgId)
        try container.encode(replyTo, forKey: .replyTo)
        try container.encode(senderId, forKey: .senderId)
        try container.encode(stateRevision, forKey: .stateRevision)
        try container.encode(sentAtMs, forKey: .sentAtMs)

        switch payload {
        case .pairRequest(let value):
            try container.encode(value, forKey: .payload)
        case .pairConfirm(let value):
            try container.encode(value, forKey: .payload)
        case .authChallenge(let value):
            try container.encode(value, forKey: .payload)
        case .authResponse(let value):
            try container.encode(value, forKey: .payload)
        case .authOk(let value):
            try container.encode(value, forKey: .payload)
        case .stateSync(let value):
            try container.encode(value, forKey: .payload)
        case .command(let value):
            try container.encode(value, forKey: .payload)
        case .handoffPrepare(let value):
            try container.encode(value, forKey: .payload)
        case .handoffReady(let value):
            try container.encode(value, forKey: .payload)
        case .handoffCommit(let value):
            try container.encode(value, forKey: .payload)
        case .handoffAbort(let value):
            try container.encode(value, forKey: .payload)
        case .savedWavesSync(let value):
            try container.encode(value, forKey: .payload)
        case .audioPoolSync(let value):
            try container.encode(value, forKey: .payload)
        case .ping(let value):
            try container.encode(value, forKey: .payload)
        case .pong(let value):
            try container.encode(value, forKey: .payload)
        case .ack(let value):
            try container.encode(value, forKey: .payload)
        case .error(let value):
            try container.encode(value, forKey: .payload)
        case .assetRequest(let value):
            try container.encode(value, forKey: .payload)
        case .assetResponse(let value):
            try container.encode(value, forKey: .payload)
        }
    }
}

// MARK: - Pairing & Auth Payloads

public struct PairRequestPayload: Codable, Sendable, Equatable {
    public let deviceId: String
    public let deviceName: String
    public let uidHash: String
    public let macAddress: String?
    public let pin: String

    public init(
        deviceId: String,
        deviceName: String,
        uidHash: String,
        macAddress: String? = nil,
        pin: String
    ) {
        self.deviceId = deviceId
        self.deviceName = deviceName
        self.uidHash = uidHash
        self.macAddress = macAddress
        self.pin = pin
    }
}

public struct PairConfirmPayload: Codable, Sendable, Equatable {
    public let accepted: Bool
    public let serverDeviceId: String?
    public let serverName: String?
    public let serverMacAddress: String?
    public let sharedSecret: String?
    public let reason: String?

    public init(
        accepted: Bool,
        serverDeviceId: String? = nil,
        serverName: String? = nil,
        serverMacAddress: String? = nil,
        sharedSecret: String? = nil,
        reason: String? = nil
    ) {
        self.accepted = accepted
        self.serverDeviceId = serverDeviceId
        self.serverName = serverName
        self.serverMacAddress = serverMacAddress
        self.sharedSecret = sharedSecret
        self.reason = reason
    }
}

public struct AuthChallengePayload: Codable, Sendable, Equatable {
    public let nonce: String
    public let serverDeviceId: String
    public let protocolVersion: Int

    public init(
        nonce: String,
        serverDeviceId: String,
        protocolVersion: Int = FlowSyncConstants.protocolVersion
    ) {
        self.nonce = nonce
        self.serverDeviceId = serverDeviceId
        self.protocolVersion = protocolVersion
    }
}

public struct AuthResponsePayload: Codable, Sendable, Equatable {
    public let deviceId: String
    public let deviceName: String
    public let uidHash: String
    public let macAddress: String?
    public let hmac: String

    public init(
        deviceId: String,
        deviceName: String,
        uidHash: String,
        macAddress: String? = nil,
        hmac: String
    ) {
        self.deviceId = deviceId
        self.deviceName = deviceName
        self.uidHash = uidHash
        self.macAddress = macAddress
        self.hmac = hmac
    }
}

public struct FlowSyncCapabilities: Codable, Sendable, Equatable {
    public let supportsBtHandoff: Bool
    public let canToggleBluetoothPower: Bool
    public let supportsWol: Bool
    public let supportsLossless: Bool
    public let supportsBleTransport: Bool
    public let supportsAssetTransfer: Bool
    public let bleL2capPsm: UInt16?

    public init(
        supportsBtHandoff: Bool = true,
        canToggleBluetoothPower: Bool = true,
        supportsWol: Bool = true,
        supportsLossless: Bool = true,
        supportsBleTransport: Bool = false,
        supportsAssetTransfer: Bool = false,
        bleL2capPsm: UInt16? = nil
    ) {
        self.supportsBtHandoff = supportsBtHandoff
        self.canToggleBluetoothPower = canToggleBluetoothPower
        self.supportsWol = supportsWol
        self.supportsLossless = supportsLossless
        self.supportsBleTransport = supportsBleTransport
        self.supportsAssetTransfer = supportsAssetTransfer
        self.bleL2capPsm = bleL2capPsm
    }

    enum CodingKeys: String, CodingKey {
        case supportsBtHandoff
        case canToggleBluetoothPower
        case supportsWol
        case supportsLossless
        case supportsBleTransport
        case supportsAssetTransfer
        case bleL2capPsm
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.supportsBtHandoff = try container.decodeIfPresent(Bool.self, forKey: .supportsBtHandoff) ?? true
        self.canToggleBluetoothPower = try container.decodeIfPresent(Bool.self, forKey: .canToggleBluetoothPower) ?? true
        self.supportsWol = try container.decodeIfPresent(Bool.self, forKey: .supportsWol) ?? true
        self.supportsLossless = try container.decodeIfPresent(Bool.self, forKey: .supportsLossless) ?? true
        self.supportsBleTransport = try container.decodeIfPresent(Bool.self, forKey: .supportsBleTransport) ?? false
        self.supportsAssetTransfer = try container.decodeIfPresent(Bool.self, forKey: .supportsAssetTransfer) ?? false
        self.bleL2capPsm = try container.decodeIfPresent(UInt16.self, forKey: .bleL2capPsm)
    }
}

public struct AuthOkPayload: Codable, Sendable, Equatable {
    public let stateSnapshot: PlaybackStateSnapshot
    public let capabilities: FlowSyncCapabilities

    public init(stateSnapshot: PlaybackStateSnapshot, capabilities: FlowSyncCapabilities) {
        self.stateSnapshot = stateSnapshot
        self.capabilities = capabilities
    }
}

// MARK: - Playback State Snapshot & DTOs

public enum FlowSyncRepeatMode: String, Codable, Sendable, CaseIterable {
    case off
    case all
    case one
}

public enum AudioTransportKindDTO: String, Codable, Sendable, CaseIterable {
    case builtIn
    case usb
    case bluetooth
    case other

    public init(from transport: AudioTransportKind) {
        switch transport {
        case .builtIn: self = .builtIn
        case .usb, .thunderbolt, .hdmiDisplayPort: self = .usb
        case .bluetooth: self = .bluetooth
        case .airPlay, .virtualOrAggregate, .other: self = .other
        }
    }
}

public struct AudioOutputInfoDTO: Codable, Sendable, Equatable {
    public let deviceName: String
    public let transport: AudioTransportKindDTO
    public let codecDisplay: String?
    public let sampleRateHz: Int?
    public let bitDepth: Int?
    public let isBitPerfect: Bool

    public init(
        deviceName: String,
        transport: AudioTransportKindDTO,
        codecDisplay: String? = nil,
        sampleRateHz: Int? = nil,
        bitDepth: Int? = nil,
        isBitPerfect: Bool = false
    ) {
        self.deviceName = deviceName
        self.transport = transport
        self.codecDisplay = codecDisplay
        self.sampleRateHz = sampleRateHz
        self.bitDepth = bitDepth
        self.isBitPerfect = isBitPerfect
    }

    public static let defaultBuiltIn = AudioOutputInfoDTO(
        deviceName: "Built-in Output",
        transport: .builtIn,
        codecDisplay: nil,
        sampleRateHz: nil,
        bitDepth: nil,
        isBitPerfect: false
    )
}

public struct SyncTrackDTO: Codable, Sendable, Equatable, Hashable {
    public let id: String
    public let albumId: String?
    public let title: String
    public let version: String?
    public let artistNames: [String]
    public let artistIds: [String]
    public let coverUri: String?
    public let durationMs: Int64
    public let hasLyrics: Bool
    public let isLiked: Bool

    public init(
        id: String,
        albumId: String? = nil,
        title: String,
        version: String? = nil,
        artistNames: [String] = [],
        artistIds: [String] = [],
        coverUri: String? = nil,
        durationMs: Int64 = 0,
        hasLyrics: Bool = false,
        isLiked: Bool = false
    ) {
        self.id = id
        self.albumId = albumId
        self.title = title
        self.version = version
        self.artistNames = artistNames
        self.artistIds = artistIds
        self.coverUri = coverUri
        self.durationMs = durationMs
        self.hasLyrics = hasLyrics
        self.isLiked = isLiked
    }

    public init(from track: YMTrack, hasLyrics: Bool? = nil, isLiked: Bool = false) {
        self.id = track.id
        self.albumId = track.primaryAlbumId
        self.title = track.title
        self.version = track.version
        self.artistNames = track.artists.map(\.name)
        self.artistIds = track.artists.map(\.id)
        self.coverUri = track.effectiveCoverUri
        self.durationMs = Int64(max(0, track.durationMs ?? 0))
        self.hasLyrics = hasLyrics ?? track.hasLyrics
        self.isLiked = isLiked
    }

    public func toYMTrack() -> YMTrack {
        let artists: [YMArtist] = artistNames.enumerated().map { index, name in
            let artistId = index < artistIds.count ? artistIds[index] : "0"
            return YMArtist(id: artistId, name: name)
        }
        let albums: [YMAlbum] = albumId.map { id in
            [YMAlbum(id: id, title: "", coverUri: coverUri)]
        } ?? []

        return YMTrack(
            id: id,
            title: title,
            version: version,
            durationMs: durationMs > 0 ? Int(durationMs) : nil,
            available: true,
            artists: artists,
            albums: albums,
            coverUri: coverUri,
            lyricsAvailable: hasLyrics
        )
    }
}

public enum RotorProtocolModeDTO: String, Codable, Sendable, CaseIterable {
    case auto
    case v2Only
    case v1Fallback

    public init(from mode: YMRotorAPIMode) {
        switch mode {
        case .auto: self = .auto
        case .v2Only: self = .v2Only
        case .v1Fallback: self = .v1Fallback
        }
    }

    public func toRotorAPIMode() -> YMRotorAPIMode {
        switch self {
        case .auto: return .auto
        case .v2Only: return .v2Only
        case .v1Fallback: return .v1Fallback
        }
    }
}

public enum WaveTuningSignalDTO: String, Codable, Sendable, CaseIterable {
    case moreLikeThis
    case lessLikeThis
    case moreDiversity

    public func toWaveTuningSignal() -> YMWaveTuningSignal {
        switch self {
        case .moreLikeThis: return .moreLikeThis
        case .lessLikeThis: return .lessLikeThis
        case .moreDiversity: return .moreDiversity
        }
    }
}

public struct WaveContextDTO: Codable, Sendable, Equatable {
    public let title: String
    public let subtitle: String
    public let seeds: [String]
    public let fallbackStationId: String
    public let idForFrom: String?
    public let fallbackTrackSeeds: [String]

    public init(
        title: String,
        subtitle: String,
        seeds: [String],
        fallbackStationId: String = "user:onyourwave",
        idForFrom: String? = nil,
        fallbackTrackSeeds: [String] = []
    ) {
        self.title = title
        self.subtitle = subtitle
        self.seeds = seeds
        self.fallbackStationId = fallbackStationId
        self.idForFrom = idForFrom
        self.fallbackTrackSeeds = fallbackTrackSeeds
    }

    public init(from context: YMWaveContext) {
        self.title = context.title
        self.subtitle = context.subtitle
        self.seeds = context.seeds
        self.fallbackStationId = context.fallbackStationId
        self.idForFrom = context.idForFrom
        self.fallbackTrackSeeds = context.fallbackTrackSeeds
    }

    public func toYMWaveContext() -> YMWaveContext {
        YMWaveContext(
            title: title,
            subtitle: subtitle,
            seeds: seeds.isEmpty ? ["user:onyourwave"] : seeds,
            fallbackStationId: fallbackStationId.isEmpty ? "user:onyourwave" : fallbackStationId,
            idForFrom: idForFrom,
            fallbackTrackSeeds: fallbackTrackSeeds
        )
    }
}

public struct RotorSyncDTO: Codable, Sendable, Equatable {
    public let isWaveActive: Bool
    public let protocolMode: RotorProtocolModeDTO
    public let sessionId: String?
    public let batchId: String?
    public let context: WaveContextDTO
    public let vibe: String
    public let activeSavedWaveId: String?
    public let excludedTrackIds: [String]
    public let recentSeenTrackIds: [String]

    public init(
        isWaveActive: Bool,
        protocolMode: RotorProtocolModeDTO = .auto,
        sessionId: String? = nil,
        batchId: String? = nil,
        context: WaveContextDTO,
        vibe: String = "default",
        activeSavedWaveId: String? = nil,
        excludedTrackIds: [String] = [],
        recentSeenTrackIds: [String] = []
    ) {
        self.isWaveActive = isWaveActive
        self.protocolMode = protocolMode
        self.sessionId = sessionId
        self.batchId = batchId
        self.context = context
        self.vibe = vibe
        self.activeSavedWaveId = activeSavedWaveId
        self.excludedTrackIds = Array(excludedTrackIds.suffix(FlowSyncConstants.maxExcludedTrackIds))
        self.recentSeenTrackIds = Array(recentSeenTrackIds.suffix(FlowSyncConstants.maxRecentSeenTrackIds))
    }
}

public struct PlaybackStateSnapshot: Codable, Sendable, Equatable {
    public let activeOwnerId: String
    public let isPlaying: Bool
    public let isBuffering: Bool
    public let positionMs: Int64
    public let durationMs: Int64
    public let playbackRate: Double
    public let volume: Float
    public let isVolumeFixed: Bool
    public let repeatMode: FlowSyncRepeatMode
    public let isShuffled: Bool
    public let lastPlayActionAtMs: Int64?
    public let audioOutputInfo: AudioOutputInfoDTO
    public let currentTrack: SyncTrackDTO?
    public let queueVersion: Int64
    public let currentQueueIndex: Int
    public let totalQueueCount: Int
    public let queueWindowStart: Int
    public let queueWindow: [SyncTrackDTO]?
    public let rotorState: RotorSyncDTO?

    public init(
        activeOwnerId: String,
        isPlaying: Bool,
        isBuffering: Bool = false,
        positionMs: Int64,
        durationMs: Int64,
        playbackRate: Double,
        volume: Float,
        isVolumeFixed: Bool = false,
        repeatMode: FlowSyncRepeatMode = .off,
        isShuffled: Bool = false,
        lastPlayActionAtMs: Int64? = nil,
        audioOutputInfo: AudioOutputInfoDTO = .defaultBuiltIn,
        currentTrack: SyncTrackDTO? = nil,
        queueVersion: Int64 = 0,
        currentQueueIndex: Int = 0,
        totalQueueCount: Int = 0,
        queueWindowStart: Int = 0,
        queueWindow: [SyncTrackDTO]? = nil,
        rotorState: RotorSyncDTO? = nil
    ) {
        self.activeOwnerId = activeOwnerId
        self.isPlaying = isPlaying
        self.isBuffering = isBuffering
        self.positionMs = positionMs
        self.durationMs = durationMs
        self.playbackRate = playbackRate
        self.volume = volume
        self.isVolumeFixed = isVolumeFixed
        self.repeatMode = repeatMode
        self.isShuffled = isShuffled
        self.lastPlayActionAtMs = lastPlayActionAtMs
        self.audioOutputInfo = audioOutputInfo
        self.currentTrack = currentTrack
        self.queueVersion = queueVersion
        self.currentQueueIndex = currentQueueIndex
        self.totalQueueCount = totalQueueCount
        self.queueWindowStart = queueWindowStart
        self.queueWindow = queueWindow
        self.rotorState = rotorState
    }

    public static func empty(ownerId: String) -> PlaybackStateSnapshot {
        PlaybackStateSnapshot(
            activeOwnerId: ownerId,
            isPlaying: false,
            isBuffering: false,
            positionMs: 0,
            durationMs: 0,
            playbackRate: 0.0,
            volume: 1.0,
            isVolumeFixed: false,
            repeatMode: .off,
            isShuffled: false,
            lastPlayActionAtMs: nil,
            audioOutputInfo: .defaultBuiltIn,
            currentTrack: nil,
            queueVersion: 0,
            currentQueueIndex: 0,
            totalQueueCount: 0,
            queueWindowStart: 0,
            queueWindow: [],
            rotorState: nil
        )
    }
}

// MARK: - Queue Windowing Helper

public struct FlowSyncQueueWindowSlice: Sendable, Equatable {
    public let currentQueueIndex: Int
    public let totalQueueCount: Int
    public let queueWindowStart: Int
    public let queueWindow: [SyncTrackDTO]?
}

public enum FlowSyncQueueWindow {
    /// Slices at most `[currentIndex - 5 ... currentIndex + 25]` from `queue`.
    /// When `includeWindow` is false (e.g. `queueVersion` unchanged), `queueWindow` is `nil`.
    public static func slice(
        queue: [YMTrack],
        currentIndex: Int,
        back: Int = FlowSyncConstants.queueWindowBack,
        ahead: Int = FlowSyncConstants.queueWindowAhead,
        includeWindow: Bool,
        likedTrackIds: Set<String> = []
    ) -> FlowSyncQueueWindowSlice {
        guard !queue.isEmpty else {
            return FlowSyncQueueWindowSlice(
                currentQueueIndex: 0,
                totalQueueCount: 0,
                queueWindowStart: 0,
                queueWindow: includeWindow ? [] : nil
            )
        }

        let clampedIndex = max(0, min(currentIndex, queue.count - 1))
        let start = max(0, clampedIndex - max(0, back))
        let end = min(queue.count - 1, clampedIndex + max(0, ahead))

        let window: [SyncTrackDTO]?
        if includeWindow {
            window = queue[start...end].map { track in
                let clean = OfflineTrackID.clean(track.id)
                let liked = likedTrackIds.contains(track.id) || likedTrackIds.contains(clean)
                return SyncTrackDTO(from: track, isLiked: liked)
            }
        } else {
            window = nil
        }

        return FlowSyncQueueWindowSlice(
            currentQueueIndex: clampedIndex,
            totalQueueCount: queue.count,
            queueWindowStart: start,
            queueWindow: window
        )
    }
}

// MARK: - Monotonic Revision Guard

public struct FlowSyncRevisionGuard: Sendable {
    public private(set) var lastAppliedRevision: Int64

    public init(initialRevision: Int64 = 0) {
        self.lastAppliedRevision = initialRevision
    }

    /// Rejects stale `state_sync` packets whose `stateRevision < lastAppliedRevision`.
    public mutating func shouldAccept(stateRevision: Int64) -> Bool {
        guard stateRevision >= lastAppliedRevision else {
            return false
        }
        lastAppliedRevision = stateRevision
        return true
    }

    public mutating func reset(to revision: Int64 = 0) {
        lastAppliedRevision = revision
    }
}

// MARK: - Commands

public enum FlowSyncCommandAction: String, Codable, Sendable, CaseIterable {
    case play
    case pause
    case togglePlayPause
    case next
    case previous
    case seek
    case setVolume
    case adjustVolume
    case setRepeat
    case toggleShuffle
    case playQueueIndex
    case removeQueueIndex
    case moveQueueItem
    case playTrackContext
    case startWave
    case changeWaveVibe
    case waveTuning
    case toggleLike
    case selectAudioOutput
}

public struct CommandPayload: Codable, Sendable, Equatable {
    public let action: FlowSyncCommandAction
    public let positionMs: Int64?
    public let volume: Float?
    public let delta: Float?
    public let repeatMode: FlowSyncRepeatMode?
    public let index: Int?
    public let fromIndex: Int?
    public let toIndex: Int?
    public let tracks: [SyncTrackDTO]?
    public let startIndex: Int?
    public let sourceTitle: String?
    public let context: WaveContextDTO?
    public let vibe: String?
    public let savedWaveId: String?
    public let signal: WaveTuningSignalDTO?
    public let trackId: String?
    public let albumId: String?
    public let deviceId: String?
    public let headphoneMac: String?
    public let headphoneName: String?
    public let targetPlatform: String?

    public init(
        action: FlowSyncCommandAction,
        positionMs: Int64? = nil,
        volume: Float? = nil,
        delta: Float? = nil,
        repeatMode: FlowSyncRepeatMode? = nil,
        index: Int? = nil,
        fromIndex: Int? = nil,
        toIndex: Int? = nil,
        tracks: [SyncTrackDTO]? = nil,
        startIndex: Int? = nil,
        sourceTitle: String? = nil,
        context: WaveContextDTO? = nil,
        vibe: String? = nil,
        savedWaveId: String? = nil,
        signal: WaveTuningSignalDTO? = nil,
        trackId: String? = nil,
        albumId: String? = nil,
        deviceId: String? = nil,
        headphoneMac: String? = nil,
        headphoneName: String? = nil,
        targetPlatform: String? = nil
    ) {
        self.action = action
        self.positionMs = positionMs
        self.volume = volume
        self.delta = delta
        self.repeatMode = repeatMode
        self.index = index
        self.fromIndex = fromIndex
        self.toIndex = toIndex
        self.tracks = tracks
        self.startIndex = startIndex
        self.sourceTitle = sourceTitle
        self.context = context
        self.vibe = vibe
        self.savedWaveId = savedWaveId
        self.signal = signal
        self.trackId = trackId
        self.albumId = albumId
        self.deviceId = deviceId
        self.headphoneMac = headphoneMac
        self.headphoneName = headphoneName
        self.targetPlatform = targetPlatform
    }

    public static func play() -> CommandPayload { CommandPayload(action: .play) }
    public static func pause() -> CommandPayload { CommandPayload(action: .pause) }
    public static func togglePlayPause() -> CommandPayload { CommandPayload(action: .togglePlayPause) }
    public static func next() -> CommandPayload { CommandPayload(action: .next) }
    public static func previous() -> CommandPayload { CommandPayload(action: .previous) }
    public static func seek(positionMs: Int64) -> CommandPayload {
        CommandPayload(action: .seek, positionMs: positionMs)
    }
    public static func setVolume(_ volume: Float) -> CommandPayload {
        CommandPayload(action: .setVolume, volume: volume)
    }
    public static func adjustVolume(delta: Float) -> CommandPayload {
        CommandPayload(action: .adjustVolume, delta: delta)
    }
    public static func setRepeat(_ mode: FlowSyncRepeatMode) -> CommandPayload {
        CommandPayload(action: .setRepeat, repeatMode: mode)
    }
    public static func toggleShuffle() -> CommandPayload { CommandPayload(action: .toggleShuffle) }
    public static func playQueueIndex(_ index: Int) -> CommandPayload {
        CommandPayload(action: .playQueueIndex, index: index)
    }
    public static func removeQueueIndex(_ index: Int) -> CommandPayload {
        CommandPayload(action: .removeQueueIndex, index: index)
    }
    public static func moveQueueItem(from fromIndex: Int, to toIndex: Int) -> CommandPayload {
        CommandPayload(action: .moveQueueItem, fromIndex: fromIndex, toIndex: toIndex)
    }
    public static func playTrackContext(tracks: [SyncTrackDTO], startIndex: Int, sourceTitle: String? = nil) -> CommandPayload {
        CommandPayload(action: .playTrackContext, tracks: tracks, startIndex: startIndex, sourceTitle: sourceTitle)
    }
    public static func startWave(context: WaveContextDTO, vibe: String = "default", savedWaveId: String? = nil) -> CommandPayload {
        CommandPayload(action: .startWave, context: context, vibe: vibe, savedWaveId: savedWaveId)
    }
    public static func changeWaveVibe(_ vibe: String) -> CommandPayload {
        CommandPayload(action: .changeWaveVibe, vibe: vibe)
    }
    public static func waveTuning(_ signal: WaveTuningSignalDTO) -> CommandPayload {
        CommandPayload(action: .waveTuning, signal: signal)
    }
    public static func toggleLike(trackId: String, albumId: String? = nil) -> CommandPayload {
        CommandPayload(action: .toggleLike, trackId: trackId, albumId: albumId)
    }
    public static func selectAudioOutput(
        deviceId: String? = nil,
        headphoneMac: String? = nil,
        headphoneName: String? = nil,
        targetPlatform: String? = nil
    ) -> CommandPayload {
        CommandPayload(
            action: .selectAudioOutput,
            deviceId: deviceId,
            headphoneMac: headphoneMac,
            headphoneName: headphoneName,
            targetPlatform: targetPlatform
        )
    }
}

// MARK: - Transactional Hand-off Payloads

public enum HeadphoneMode: String, Codable, Sendable, CaseIterable {
    case singlePointAuto
    case multipoint
    case speakersOnly
}

public enum HandoffAbortReason: String, Codable, Sendable, CaseIterable {
    case timeout = "TIMEOUT"
    case headphonesConnectTimeout = "HEADPHONES_CONNECT_TIMEOUT"
    case streamError = "STREAM_ERROR"
    case offlineNoNetwork = "OFFLINE_NO_NETWORK"
    case bluetoothUnavailable = "BLUETOOTH_UNAVAILABLE"
    case userCancelled = "USER_CANCELLED"
    case peerDisconnected = "PEER_DISCONNECTED"
}

public struct HandoffPreparePayload: Codable, Sendable, Equatable {
    public let targetOwnerId: String
    public let snapshot: PlaybackStateSnapshot?
    public let transferHeadphones: Bool
    public let headphoneMode: HeadphoneMode
    public let headphoneMac: String?
    public let headphoneName: String?
    public let timeoutMs: Int

    public init(
        targetOwnerId: String,
        snapshot: PlaybackStateSnapshot? = nil,
        transferHeadphones: Bool,
        headphoneMode: HeadphoneMode = .singlePointAuto,
        headphoneMac: String? = nil,
        headphoneName: String? = nil,
        timeoutMs: Int = 18000
    ) {
        self.targetOwnerId = targetOwnerId
        self.snapshot = snapshot
        self.transferHeadphones = transferHeadphones
        self.headphoneMode = headphoneMode
        self.headphoneMac = headphoneMac
        self.headphoneName = headphoneName
        self.timeoutMs = timeoutMs
    }
}

public struct HandoffReadyPayload: Codable, Sendable, Equatable {
    public let ready: Bool
    public let preparedTrackId: String?
    public let preparedPositionMs: Int64
    public let canToggleBluetoothPower: Bool?
    public let headphoneMac: String?
    public let headphoneName: String?
    public let isPlaying: Bool?
    public let snapshot: PlaybackStateSnapshot?
    public let bluetoothReleased: Bool?

    public init(
        ready: Bool,
        preparedTrackId: String? = nil,
        preparedPositionMs: Int64,
        canToggleBluetoothPower: Bool? = nil,
        headphoneMac: String? = nil,
        headphoneName: String? = nil,
        isPlaying: Bool? = nil,
        snapshot: PlaybackStateSnapshot? = nil,
        bluetoothReleased: Bool? = nil
    ) {
        self.ready = ready
        self.preparedTrackId = preparedTrackId
        self.preparedPositionMs = preparedPositionMs
        self.canToggleBluetoothPower = canToggleBluetoothPower
        self.headphoneMac = headphoneMac
        self.headphoneName = headphoneName
        self.isPlaying = isPlaying
        self.snapshot = snapshot
        self.bluetoothReleased = bluetoothReleased
    }
}

public struct HandoffCommitPayload: Codable, Sendable, Equatable {
    public let newOwnerId: String
    public let exactPositionMs: Int64
    public let wasPlaying: Bool
    public let snapshot: PlaybackStateSnapshot?
    public let bluetoothReleased: Bool?

    public init(
        newOwnerId: String,
        exactPositionMs: Int64,
        wasPlaying: Bool,
        snapshot: PlaybackStateSnapshot? = nil,
        bluetoothReleased: Bool? = nil
    ) {
        self.newOwnerId = newOwnerId
        self.exactPositionMs = exactPositionMs
        self.wasPlaying = wasPlaying
        self.snapshot = snapshot
        self.bluetoothReleased = bluetoothReleased
    }
}

public struct HandoffAbortPayload: Codable, Sendable, Equatable {
    public let reason: HandoffAbortReason
    public let restoreOwnerId: String
    public let message: String?

    public init(
        reason: HandoffAbortReason,
        restoreOwnerId: String,
        message: String? = nil
    ) {
        self.reason = reason
        self.restoreOwnerId = restoreOwnerId
        self.message = message
    }
}

// MARK: - Service Payloads (Ping, Pong, Ack, Error)

public struct PingPayload: Codable, Sendable, Equatable {
    public let clientTimeMs: Int64

    public init(clientTimeMs: Int64) {
        self.clientTimeMs = clientTimeMs
    }
}

public struct PongPayload: Codable, Sendable, Equatable {
    public let clientTimeMs: Int64
    public let serverTimeMs: Int64

    public init(clientTimeMs: Int64, serverTimeMs: Int64) {
        self.clientTimeMs = clientTimeMs
        self.serverTimeMs = serverTimeMs
    }
}

public struct AckPayload: Codable, Sendable, Equatable {
    public let status: String
    public let action: String?

    public init(status: String = "ok", action: String? = nil) {
        self.status = status
        self.action = action
    }
}

public struct ErrorPayload: Codable, Sendable, Equatable {
    public let code: String
    public let message: String
    public let recoverable: Bool

    public init(code: String, message: String, recoverable: Bool = true) {
        self.code = code
        self.message = message
        self.recoverable = recoverable
    }
}

// MARK: - Saved Waves & Shared Audio Pool Payloads

public struct SavedWaveAnchorDTO: Codable, Sendable, Equatable, Hashable {
    public let id: String
    public let albumId: String?
    public let title: String
    public let artistId: String?
    public let artistName: String
    public let coverUri: String?

    public init(
        id: String,
        albumId: String? = nil,
        title: String,
        artistId: String? = nil,
        artistName: String,
        coverUri: String? = nil
    ) {
        self.id = id
        self.albumId = albumId
        self.title = title
        self.artistId = artistId
        self.artistName = artistName
        self.coverUri = coverUri
    }

    public init(from anchor: SavedWaveAnchorTrack) {
        self.id = anchor.id
        self.albumId = anchor.albumId
        self.title = anchor.title
        self.artistId = anchor.artistId
        self.artistName = anchor.artistName
        self.coverUri = anchor.coverUri
    }

    public func toDomain() -> SavedWaveAnchorTrack {
        SavedWaveAnchorTrack(
            id: id,
            albumId: albumId,
            title: title,
            artistId: artistId,
            artistName: artistName,
            coverUri: coverUri
        )
    }
}

public struct SavedWavePresetDTO: Codable, Sendable, Equatable {
    public let id: String
    public let ownerUid: String
    public let name: String
    public let iconRaw: String
    public let accentHex: String
    public let baseContextSeeds: [String]
    public let baseContextTitle: String
    public let baseFallbackStationId: String
    public let vibeRaw: String
    public let anchorTracks: [SavedWaveAnchorDTO]
    public let excludedTrackIds: [String]
    public let createdAtMs: Int64
    public let updatedAtMs: Int64

    public init(
        id: String,
        ownerUid: String,
        name: String,
        iconRaw: String,
        accentHex: String = "#F2C12E",
        baseContextSeeds: [String],
        baseContextTitle: String,
        baseFallbackStationId: String,
        vibeRaw: String,
        anchorTracks: [SavedWaveAnchorDTO],
        excludedTrackIds: [String] = [],
        createdAtMs: Int64,
        updatedAtMs: Int64
    ) {
        self.id = id
        self.ownerUid = ownerUid
        self.name = name
        self.iconRaw = iconRaw
        self.accentHex = accentHex
        self.baseContextSeeds = baseContextSeeds
        self.baseContextTitle = baseContextTitle
        self.baseFallbackStationId = baseFallbackStationId
        self.vibeRaw = vibeRaw
        self.anchorTracks = anchorTracks
        self.excludedTrackIds = excludedTrackIds
        self.createdAtMs = createdAtMs
        self.updatedAtMs = updatedAtMs
    }

    public init(from preset: SavedWavePreset) {
        self.id = preset.id.uuidString
        self.ownerUid = preset.ownerUid
        self.name = preset.name
        self.iconRaw = preset.icon.rawValue
        self.accentHex = preset.accentHex
        self.baseContextSeeds = preset.baseContextSeeds
        self.baseContextTitle = preset.baseContextTitle
        self.baseFallbackStationId = preset.baseFallbackStationId
        self.vibeRaw = preset.vibe.rawValue
        self.anchorTracks = preset.anchorTracks.map(SavedWaveAnchorDTO.init(from:))
        self.excludedTrackIds = preset.excludedTrackIds
        self.createdAtMs = Int64(preset.createdAt.timeIntervalSince1970 * 1000)
        self.updatedAtMs = Int64(preset.updatedAt.timeIntervalSince1970 * 1000)
    }

    public func toDomain() -> SavedWavePreset? {
        guard let uuid = UUID(uuidString: id) else { return nil }
        return SavedWavePreset(
            id: uuid,
            ownerUid: ownerUid,
            name: name,
            icon: SavedWaveIcon(rawValue: iconRaw) ?? .waveform,
            accentHex: accentHex,
            baseContextSeeds: baseContextSeeds,
            baseContextTitle: baseContextTitle,
            baseFallbackStationId: baseFallbackStationId,
            vibe: YMWaveVibePreset(rawValue: vibeRaw) ?? .defaultWave,
            anchorTracks: anchorTracks.map { $0.toDomain() },
            excludedTrackIds: excludedTrackIds,
            createdAt: Date(timeIntervalSince1970: Double(createdAtMs) / 1000.0),
            updatedAt: Date(timeIntervalSince1970: Double(updatedAtMs) / 1000.0)
        )
    }
}

public struct SavedWaveTombstoneDTO: Codable, Sendable, Equatable {
    public let id: String
    public let deletedAtMs: Int64

    public init(id: String, deletedAtMs: Int64) {
        self.id = id
        self.deletedAtMs = deletedAtMs
    }
}

public struct SavedWavesSyncPayload: Codable, Sendable, Equatable {
    public let presets: [SavedWavePresetDTO]
    public let deletedPresets: [SavedWaveTombstoneDTO]

    public init(presets: [SavedWavePresetDTO], deletedPresets: [SavedWaveTombstoneDTO] = []) {
        self.presets = presets
        self.deletedPresets = deletedPresets
    }
}

public struct SharedAudioDeviceDTO: Codable, Sendable, Equatable, Identifiable, Hashable {
    public let id: String
    public let name: String
    public let transport: AudioTransportKindDTO
    public let hostPlatform: String
    public let bluetoothMac: String?
    public let systemDeviceId: String?
    public let isConnectedOnMac: Bool
    public let isConnectedOnAndroid: Bool
    public let isSelected: Bool

    public init(
        id: String,
        name: String,
        transport: AudioTransportKindDTO,
        hostPlatform: String,
        bluetoothMac: String? = nil,
        systemDeviceId: String? = nil,
        isConnectedOnMac: Bool = false,
        isConnectedOnAndroid: Bool = false,
        isSelected: Bool = false
    ) {
        self.id = id
        self.name = name
        self.transport = transport
        self.hostPlatform = hostPlatform
        self.bluetoothMac = bluetoothMac
        self.systemDeviceId = systemDeviceId
        self.isConnectedOnMac = isConnectedOnMac
        self.isConnectedOnAndroid = isConnectedOnAndroid
        self.isSelected = isSelected
    }
}

public struct AudioPoolSyncPayload: Codable, Sendable, Equatable {
    public let devices: [SharedAudioDeviceDTO]
    public let selectedHeadphoneMac: String?
    public let selectedHeadphoneName: String?

    public init(
        devices: [SharedAudioDeviceDTO],
        selectedHeadphoneMac: String? = nil,
        selectedHeadphoneName: String? = nil
    ) {
        self.devices = devices
        self.selectedHeadphoneMac = selectedHeadphoneMac
        self.selectedHeadphoneName = selectedHeadphoneName
    }
}

// MARK: - v2.1 Asset Transfer Payloads (Covers & Lyrics)

public enum FlowSyncAssetKind: String, Codable, Sendable, CaseIterable {
    case cover
    case coverThumb
    case lyricsLrc
    case lyricsPlain
}

public struct AssetRequestPayload: Codable, Sendable, Equatable {
    public let requestId: String
    public let kind: FlowSyncAssetKind
    public let trackId: String
    public let coverUri: String?
    public let maxDimensionPx: Int?
    public let preferL2cap: Bool

    public init(
        requestId: String = UUID().uuidString,
        kind: FlowSyncAssetKind,
        trackId: String,
        coverUri: String? = nil,
        maxDimensionPx: Int? = nil,
        preferL2cap: Bool = true
    ) {
        self.requestId = requestId
        self.kind = kind
        self.trackId = trackId
        self.coverUri = coverUri
        self.maxDimensionPx = maxDimensionPx
        self.preferL2cap = preferL2cap
    }
}

public struct AssetResponsePayload: Codable, Sendable, Equatable {
    public let requestId: String
    public let kind: FlowSyncAssetKind
    public let trackId: String
    public let coverUri: String?
    public let found: Bool
    public let deliveredViaL2cap: Bool
    public let mimeType: String?
    public let dataBase64: String?
    public let textContent: String?
    public let errorReason: String?

    public init(
        requestId: String,
        kind: FlowSyncAssetKind,
        trackId: String,
        coverUri: String? = nil,
        found: Bool,
        deliveredViaL2cap: Bool = false,
        mimeType: String? = nil,
        dataBase64: String? = nil,
        textContent: String? = nil,
        errorReason: String? = nil
    ) {
        self.requestId = requestId
        self.kind = kind
        self.trackId = trackId
        self.coverUri = coverUri
        self.found = found
        self.deliveredViaL2cap = deliveredViaL2cap
        self.mimeType = mimeType
        self.dataBase64 = dataBase64
        self.textContent = textContent
        self.errorReason = errorReason
    }
}

public struct L2capAssetMeta: Codable, Sendable, Equatable {
    public let requestId: String
    public let kind: FlowSyncAssetKind
    public let trackId: String
    public let coverUri: String?
    public let mimeType: String

    public init(
        requestId: String,
        kind: FlowSyncAssetKind,
        trackId: String,
        coverUri: String? = nil,
        mimeType: String
    ) {
        self.requestId = requestId
        self.kind = kind
        self.trackId = trackId
        self.coverUri = coverUri
        self.mimeType = mimeType
    }
}
