import Foundation
import CoreBluetooth
#if canImport(AppKit)
import AppKit
#endif

/// Compact metadata exposed via `bleInfoCharacteristicUUID` so Android can identify the Mac before WebSocket/auth.
public struct FlowSyncBleInfoPayload: Codable, Sendable, Equatable {
    public let v: Int
    public let id: String
    public let name: String
    public let uidHash: String
    public let mac: String?
    public let lanPort: UInt16
    public let l2capPsm: UInt16?

    public init(v: Int = 2, id: String, name: String, uidHash: String, mac: String?, lanPort: UInt16, l2capPsm: UInt16? = nil) {
        self.v = v
        self.id = id
        self.name = name
        self.uidHash = uidHash
        self.mac = mac
        self.lanPort = lanPort
        self.l2capPsm = l2capPsm
    }
}

/// Priority-aware BLE TX queue with coalescing of unsent `state_sync` messages.
public struct FlowSyncBleTxQueue: Sendable {
    public struct QueuedMessage: Sendable {
        public let messageType: FlowSyncMessageType
        public let stateRevision: Int64
        public let hasQueueWindow: Bool
        public var chunks: [Data]
        public var nextChunkIndex: Int = 0

        public init(
            messageType: FlowSyncMessageType,
            stateRevision: Int64,
            hasQueueWindow: Bool,
            chunks: [Data]
        ) {
            self.messageType = messageType
            self.stateRevision = stateRevision
            self.hasQueueWindow = hasQueueWindow
            self.chunks = chunks
        }
    }

    public private(set) var highPriority: [QueuedMessage] = []
    public private(set) var normalPriority: [QueuedMessage] = []

    public init() {}

    public var isEmpty: Bool {
        highPriority.isEmpty && normalPriority.isEmpty
    }

    public mutating func enqueue(
        messageType: FlowSyncMessageType,
        stateRevision: Int64,
        hasQueueWindow: Bool,
        highPriority isHigh: Bool,
        chunks: [Data]
    ) {
        guard !chunks.isEmpty else { return }
        let item = QueuedMessage(
            messageType: messageType,
            stateRevision: stateRevision,
            hasQueueWindow: hasQueueWindow,
            chunks: chunks
        )
        if isHigh {
            highPriority.append(item)
            return
        }

        if messageType == .stateSync {
            if let idx = normalPriority.firstIndex(where: {
                $0.messageType == .stateSync &&
                $0.nextChunkIndex == 0 &&
                $0.stateRevision <= stateRevision &&
                !($0.hasQueueWindow && !hasQueueWindow)
            }) {
                normalPriority[idx] = item
                return
            }
        }
        normalPriority.append(item)
    }

    public func peekNextChunk() -> Data? {
        if let first = highPriority.first, first.nextChunkIndex < first.chunks.count {
            return first.chunks[first.nextChunkIndex]
        }
        if let first = normalPriority.first, first.nextChunkIndex < first.chunks.count {
            return first.chunks[first.nextChunkIndex]
        }
        return nil
    }

    public mutating func popNextChunk() {
        if !highPriority.isEmpty {
            highPriority[0].nextChunkIndex += 1
            if highPriority[0].nextChunkIndex >= highPriority[0].chunks.count {
                highPriority.removeFirst()
            }
            return
        }
        if !normalPriority.isEmpty {
            normalPriority[0].nextChunkIndex += 1
            if normalPriority[0].nextChunkIndex >= normalPriority[0].chunks.count {
                normalPriority.removeFirst()
            }
        }
    }

    public mutating func clear() {
        highPriority.removeAll()
        normalPriority.removeAll()
    }
}

/// CoreBluetooth GATT Peripheral (`CBPeripheralManager`) implementation of `FlowSyncTransport` for macOS.
public final class FlowSyncBleServer: NSObject, FlowSyncTransport, @unchecked Sendable {
    public let events: AsyncStream<FlowSyncTransportEvent>
    private let continuation: AsyncStream<FlowSyncTransportEvent>.Continuation

    private let security: FlowSyncSecurity
    private let bleQueue = DispatchQueue(label: "com.flow.yandexmusic.flowsync.ble", qos: .userInitiated)
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()

    private let serviceUUID = CBUUID(string: FlowSyncConstants.bleServiceUUID)
    private let rxUUID = CBUUID(string: FlowSyncConstants.bleRxCharacteristicUUID)
    private let txUUID = CBUUID(string: FlowSyncConstants.bleTxCharacteristicUUID)
    private let infoUUID = CBUUID(string: FlowSyncConstants.bleInfoCharacteristicUUID)

    private var peripheralManager: CBPeripheralManager?
    private var rxCharacteristic: CBMutableCharacteristic?
    private var txCharacteristic: CBMutableCharacteristic?
    private var infoCharacteristic: CBMutableCharacteristic?
    private var isStarted: Bool = false
    private var isServiceAdded: Bool = false

    private var displayName: String
    private var ownerUid: String?
    private var macAddress: String?
    private var lanPort: UInt16
    private var capabilities: FlowSyncCapabilities
    private var snapshotProvider: @Sendable () async -> PlaybackStateSnapshot
    private var currentRevision: Int64 = 0
    private var localDeviceIdCache: String = ""
    private var wakeObserver: NSObjectProtocol?
    private var heartbeatTimer: DispatchSourceTimer?
    private var publishedL2capPsm: CBL2CAPPSM = 0
    private var l2capSessions: [ObjectIdentifier: FlowSyncMacL2capSession] = [:]
    private var l2capSessionByPeerId: [String: FlowSyncMacL2capSession] = [:]

    private final class CentralSession {
        let central: CBCentral
        let nonce: String
        let reassembler = FlowSyncBleReassembler()
        var txQueue = FlowSyncBleTxQueue()
        var crypto: FlowSyncBleCrypto?
        var sharedSecret: String?
        var isAuthenticated: Bool = false
        var isRejected: Bool = false
        var peerId: String?
        var peerName: String?
        var msgSeq: UInt16 = 0
        var pendingPings: [String: TimeInterval] = [:]
        var lastActivityUptime: TimeInterval = ProcessInfo.processInfo.systemUptime
        var authTimeoutWorkItem: DispatchWorkItem?

        init(central: CBCentral, nonce: String) {
            self.central = central
            self.nonce = nonce
        }

        var negotiatedMtu: Int {
            max(23, min(central.maximumUpdateValueLength + 3, 515))
        }

        func nextMsgSeq() -> UInt16 {
            msgSeq &+= 1
            return msgSeq
        }
    }

    private var sessions: [UUID: CentralSession] = [:]

    public init(
        security: FlowSyncSecurity = .shared,
        displayName: String = Host.current().localizedName ?? "Mac",
        ownerUid: String? = nil,
        macAddress: String? = FlowSyncSecurity.localMacAddress(),
        lanPort: UInt16 = FlowSyncConstants.defaultServerPort,
        capabilities: FlowSyncCapabilities = FlowSyncCapabilities(
            supportsBtHandoff: true,
            canToggleBluetoothPower: true,
            supportsWol: true,
            supportsLossless: true,
            supportsBleTransport: true
        ),
        snapshotProvider: @escaping @Sendable () async -> PlaybackStateSnapshot = {
            PlaybackStateSnapshot.empty(ownerId: "")
        }
    ) {
        let (stream, continuation) = AsyncStream.makeStream(of: FlowSyncTransportEvent.self)
        self.events = stream
        self.continuation = continuation
        self.security = security
        self.displayName = displayName
        self.ownerUid = ownerUid
        self.macAddress = macAddress
        self.lanPort = lanPort
        self.capabilities = capabilities
        self.snapshotProvider = snapshotProvider
        super.init()
    }

    deinit {
        if let wakeObserver {
            #if canImport(AppKit)
            NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver)
            #endif
        }
        heartbeatTimer?.cancel()
        continuation.finish()
    }

    // MARK: - Configuration

    public var hasActiveConnections: Bool {
        bleQueue.sync {
            sessions.values.contains { $0.isAuthenticated }
        }
    }

    public func updateLocalContext(
        ownerUid: String?,
        displayName: String? = nil,
        macAddress: String? = nil,
        lanPort: UInt16? = nil
    ) async {
        let resolvedId = await security.localDeviceId()
        bleQueue.async { [weak self] in
            guard let self else { return }
            self.localDeviceIdCache = resolvedId
            self.ownerUid = ownerUid
            if let displayName { self.displayName = displayName }
            if let macAddress { self.macAddress = macAddress }
            if let lanPort { self.lanPort = lanPort }
            if self.isStarted, let pm = self.peripheralManager, pm.state == .poweredOn, self.isServiceAdded {
                self.restartAdvertisingLocked()
            }
        }
    }

    public func updateLanPort(_ port: UInt16) {
        bleQueue.async { [weak self] in
            self?.lanPort = port
        }
    }

    public func updateCapabilities(_ capabilities: FlowSyncCapabilities) {
        bleQueue.async { [weak self] in
            guard let self else { return }
            self.capabilities = FlowSyncCapabilities(
                supportsBtHandoff: capabilities.supportsBtHandoff,
                canToggleBluetoothPower: capabilities.canToggleBluetoothPower,
                supportsWol: capabilities.supportsWol,
                supportsLossless: capabilities.supportsLossless,
                supportsBleTransport: true,
                supportsAssetTransfer: true,
                bleL2capPsm: self.publishedL2capPsm > 0 ? UInt16(self.publishedL2capPsm) : nil
            )
        }
    }

    public func updateStateRevision(_ revision: Int64) {
        bleQueue.async { [weak self] in
            guard let self else { return }
            self.currentRevision = max(self.currentRevision, revision)
        }
    }

    public func setSnapshotProvider(_ provider: @escaping @Sendable () async -> PlaybackStateSnapshot) {
        bleQueue.async { [weak self] in
            self?.snapshotProvider = provider
        }
    }

    // MARK: - FlowSyncTransport

    public func start() async throws {
        let deviceId = await security.localDeviceId()
        bleQueue.async { [weak self] in
            guard let self else { return }
            self.localDeviceIdCache = deviceId
            guard !self.isStarted else { return }

            guard Self.hasBluetoothPermission() else {
                self.continuation.yield(.bleStatusChanged(.unauthorized))
                self.continuation.yield(.stateChanged(.failed("Нет доступа к Bluetooth")))
                return
            }

            self.isStarted = true
            self.continuation.yield(.bleStatusChanged(.starting))
            self.installWakeObserverLocked()
            self.startHeartbeatTimerLocked()

            if self.peripheralManager == nil {
                self.peripheralManager = CBPeripheralManager(
                    delegate: self,
                    queue: self.bleQueue,
                    options: [CBPeripheralManagerOptionShowPowerAlertKey: false]
                )
            } else if self.peripheralManager?.state == .poweredOn {
                self.setupServiceIfNeededLocked()
            }
        }
    }

    public func stop() async {
        bleQueue.async { [weak self] in
            guard let self else { return }
            self.isStarted = false
            self.heartbeatTimer?.cancel()
            self.heartbeatTimer = nil
            if let wakeObserver = self.wakeObserver {
                #if canImport(AppKit)
                NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver)
                #endif
                self.wakeObserver = nil
            }
            self.peripheralManager?.stopAdvertising()
            if self.publishedL2capPsm != 0 {
                self.peripheralManager?.unpublishL2CAPChannel(self.publishedL2capPsm)
                self.publishedL2capPsm = 0
            }
            self.closeL2capChannelsLocked(reason: "BLE_STOPPED")
            self.peripheralManager?.removeAllServices()
            self.isServiceAdded = false
            self.cleanupAllSessionsLocked(reason: "BLE_STOPPED")
            self.continuation.yield(.bleStatusChanged(.stopped))
            self.continuation.yield(.stateChanged(.stopped))
        }
    }

    public func send(_ envelope: FlowSyncEnvelope, to peerId: String? = nil) async throws {
        let data: Data
        do {
            data = try encoder.encode(envelope)
        } catch {
            throw FlowSyncTransportError.encodingFailed
        }

        let isHigh = Self.isHighPriority(envelope.type)
        let hasWindow = Self.hasQueueWindow(envelope)

        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            bleQueue.async { [weak self] in
                guard let self else {
                    cont.resume(throwing: FlowSyncTransportError.notRunning)
                    return
                }
                guard self.isStarted else {
                    cont.resume(throwing: FlowSyncTransportError.notRunning)
                    return
                }
                let targets: [CentralSession]
                if let peerId {
                    targets = self.sessions.values.filter { $0.isAuthenticated && $0.peerId == peerId }
                } else {
                    targets = self.sessions.values.filter { $0.isAuthenticated }
                }
                guard !targets.isEmpty else {
                    cont.resume(throwing: FlowSyncTransportError.peerNotConnected(peerId))
                    return
                }

                for session in targets {
                    self.enqueueLocked(
                        data: data,
                        messageType: envelope.type,
                        stateRevision: envelope.stateRevision,
                        hasQueueWindow: hasWindow,
                        highPriority: isHigh,
                        session: session
                    )
                    self.drainTxQueueLocked(for: session)
                }
                cont.resume(returning: ())
            }
        }
    }

    public func sendAssetViaL2cap(peerId: String, meta: L2capAssetMeta, rawBytes: Data) async throws -> Bool {
        for attempt in 0..<10 {
            let outcome: Bool? = await withCheckedContinuation { cont in
                bleQueue.async { [weak self] in
                    guard let self else {
                        cont.resume(returning: false)
                        return
                    }
                    if let session = self.l2capSessionByPeerId[peerId] {
                        cont.resume(returning: session.sendAsset(meta: meta, rawBytes: rawBytes))
                        return
                    }
                    // If an L2CAP channel is open and waiting for HELLO frame, wait briefly before GATT fallback.
                    if self.l2capSessions.values.contains(where: { $0.peerId == nil }) && attempt < 9 {
                        cont.resume(returning: nil)
                    } else {
                        cont.resume(returning: false)
                    }
                }
            }
            if let outcome {
                return outcome
            }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return false
    }

    public func closeL2capChannels() {
        bleQueue.async { [weak self] in
            self?.closeL2capChannelsLocked(reason: "HANDOFF_OR_RESET")
        }
    }

    private func closeL2capChannelsLocked(reason: String) {
        let all = Array(l2capSessions.values)
        l2capSessions.removeAll()
        l2capSessionByPeerId.removeAll()
        for s in all {
            s.close(reason: reason)
        }
    }

    private func validateL2capHello(frameType: UInt8, flags: UInt8, body: Data) -> (peerId: String, crypto: FlowSyncL2capCrypto)? {
        bleQueue.sync {
            for session in sessions.values where session.isAuthenticated {
                guard let secret = session.sharedSecret, let peerId = session.peerId else { continue }
                guard let candidateCrypto = try? FlowSyncL2capCrypto(
                    sharedSecretBase64: secret,
                    challengeNonce: session.nonce,
                    isServer: true
                ) else {
                    continue
                }
                if let decoded = try? FlowSyncL2capFraming.decodeFrame(
                    frameTypeRaw: frameType,
                    flags: flags,
                    encryptedBody: body,
                    crypto: candidateCrypto
                ),
                   case .hello(let hello) = decoded,
                   hello.deviceId == peerId && hello.nonce == session.nonce {
                    return (peerId, candidateCrypto)
                }
            }
            return nil
        }
    }

    public func disconnectPeer(_ peerId: String, code: UInt16, reason: String?) async {
        bleQueue.async { [weak self] in
            guard let self else { return }
            let matchingIds = self.sessions.values.filter { $0.peerId == peerId }.map(\.central.identifier)
            for id in matchingIds {
                self.removeSessionLocked(centralId: id, reason: reason ?? "DISCONNECTED")
            }
        }
    }

    // MARK: - Helpers & Permissions

    private static func hasBluetoothPermission() -> Bool {
        guard Bundle.main.object(forInfoDictionaryKey: "NSBluetoothAlwaysUsageDescription") != nil else {
            return false
        }
        let auth = CBManager.authorization
        return auth != .denied && auth != .restricted
    }

    private static func isHighPriority(_ type: FlowSyncMessageType) -> Bool {
        switch type {
        case .command, .ack, .handoffPrepare, .handoffReady, .handoffCommit, .handoffAbort,
             .ping, .pong, .authChallenge, .authResponse, .authOk, .pairRequest, .pairConfirm, .error:
            return true
        case .stateSync, .savedWavesSync, .audioPoolSync, .assetRequest, .assetResponse:
            return false
        }
    }

    private static func hasQueueWindow(_ envelope: FlowSyncEnvelope) -> Bool {
        if case .stateSync(let snap) = envelope.payload {
            return snap.queueWindow != nil
        }
        return false
    }

    private func advertisingLocalNameLocked() -> String {
        let uidHash = ownerUid.map { FlowSyncSecurity.computeUidHash(ownerUid: $0) } ?? ""
        let prefix = String(uidHash.prefix(4))
        return prefix.isEmpty ? "FLW:0000" : "FLW:\(prefix)"
    }

    private func setupServiceIfNeededLocked() {
        guard let pm = peripheralManager, pm.state == .poweredOn, !isServiceAdded else { return }
        pm.removeAllServices()

        let rx = CBMutableCharacteristic(
            type: rxUUID,
            properties: [.write, .writeWithoutResponse],
            value: nil,
            permissions: [.writeable]
        )
        let tx = CBMutableCharacteristic(
            type: txUUID,
            properties: [.notify],
            value: nil,
            permissions: [.readable]
        )
        let info = CBMutableCharacteristic(
            type: infoUUID,
            properties: [.read],
            value: nil,
            permissions: [.readable]
        )
        let service = CBMutableService(type: serviceUUID, primary: true)
        service.characteristics = [rx, tx, info]

        self.rxCharacteristic = rx
        self.txCharacteristic = tx
        self.infoCharacteristic = info
        pm.add(service)
    }

    private func restartAdvertisingLocked() {
        guard let pm = peripheralManager, pm.state == .poweredOn, isServiceAdded, isStarted else { return }
        pm.stopAdvertising()
        pm.startAdvertising([
            CBAdvertisementDataServiceUUIDsKey: [serviceUUID],
            CBAdvertisementDataLocalNameKey: advertisingLocalNameLocked()
        ])
        if sessions.values.contains(where: { $0.isAuthenticated }) {
            continuation.yield(.bleStatusChanged(.connected))
        } else {
            continuation.yield(.bleStatusChanged(.advertising))
        }
    }

    private func installWakeObserverLocked() {
        #if canImport(AppKit)
        guard wakeObserver == nil else { return }
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            guard let self else { return }
            self.bleQueue.asyncAfter(deadline: .now() + .milliseconds(500)) { [weak self] in
                guard let self, self.isStarted, let pm = self.peripheralManager,
                      pm.state == .poweredOn, !pm.isAdvertising else { return }
                if self.isServiceAdded {
                    self.restartAdvertisingLocked()
                } else {
                    self.setupServiceIfNeededLocked()
                }
            }
        }
        #endif
    }

    private func startHeartbeatTimerLocked() {
        heartbeatTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: bleQueue)
        timer.schedule(deadline: .now() + .seconds(30), repeating: .seconds(30))
        timer.setEventHandler { [weak self] in
            self?.performHeartbeatLocked()
        }
        timer.resume()
        heartbeatTimer = timer
    }

    private func performHeartbeatLocked() {
        let nowUptime = ProcessInfo.processInfo.systemUptime
        let staleIds = sessions.values
            .filter { $0.isAuthenticated && (nowUptime - $0.lastActivityUptime) > 90.0 }
            .map(\.central.identifier)
        for id in staleIds {
            removeSessionLocked(centralId: id, reason: "BLE_HEARTBEAT_TIMEOUT")
        }

        let clientTimeMs = Int64(Date().timeIntervalSince1970 * 1000)
        let deviceId = localDeviceIdCache
        for session in sessions.values where session.isAuthenticated {
            let pingEnv = FlowSyncEnvelope(
                senderId: deviceId,
                stateRevision: currentRevision,
                payload: .ping(PingPayload(clientTimeMs: clientTimeMs))
            )
            guard let data = try? encoder.encode(pingEnv) else { continue }
            session.pendingPings[pingEnv.msgId] = nowUptime
            if session.pendingPings.count > 16 {
                let oldest = session.pendingPings.sorted { $0.value < $1.value }.prefix(session.pendingPings.count - 16).map(\.key)
                for k in oldest { session.pendingPings.removeValue(forKey: k) }
            }
            enqueueLocked(
                data: data,
                messageType: .ping,
                stateRevision: currentRevision,
                hasQueueWindow: false,
                highPriority: true,
                session: session
            )
            drainTxQueueLocked(for: session)
        }
    }

    private func enqueueLocked(
        data: Data,
        messageType: FlowSyncMessageType,
        stateRevision: Int64,
        hasQueueWindow: Bool,
        highPriority: Bool,
        session: CentralSession
    ) {
        guard let chunks = try? FlowSyncBleFraming.encode(
            envelopeData: data,
            highPriority: highPriority,
            msgSeq: session.nextMsgSeq(),
            negotiatedMtu: session.negotiatedMtu,
            crypto: session.crypto
        ) else {
            return
        }
        session.txQueue.enqueue(
            messageType: messageType,
            stateRevision: stateRevision,
            hasQueueWindow: hasQueueWindow,
            highPriority: highPriority,
            chunks: chunks
        )
    }

    private func drainTxQueueLocked(for session: CentralSession) {
        guard let pm = peripheralManager, let txChar = txCharacteristic else { return }
        while let chunk = session.txQueue.peekNextChunk() {
            let sent = pm.updateValue(chunk, for: txChar, onSubscribedCentrals: [session.central])
            if sent {
                session.txQueue.popNextChunk()
            } else {
                break
            }
        }
    }

    private func cleanupAllSessionsLocked(reason: String) {
        let allIds = Array(sessions.keys)
        for id in allIds {
            removeSessionLocked(centralId: id, reason: reason)
        }
    }

    private func removeSessionLocked(centralId: UUID, reason: String) {
        guard let session = sessions.removeValue(forKey: centralId) else { return }
        session.authTimeoutWorkItem?.cancel()
        session.authTimeoutWorkItem = nil
        session.txQueue.clear()
        session.reassembler.reset()
        if session.isAuthenticated {
            continuation.yield(.peerDisconnected(peerId: session.peerId, reason: reason))
            if isStarted, peripheralManager?.state == .poweredOn, isServiceAdded,
               !sessions.values.contains(where: { $0.isAuthenticated }) {
                continuation.yield(.bleStatusChanged(.advertising))
            }
        }
    }

    // MARK: - Incoming Frame Processing

    private func handleIncomingMessageData(_ data: Data, centralId: UUID) async {
        guard let envelope = try? decoder.decode(FlowSyncEnvelope.self, from: data) else {
            bleQueue.async { [weak self] in
                guard let self, let session = self.sessions[centralId], !session.isAuthenticated else { return }
                self.removeSessionLocked(centralId: centralId, reason: "INVALID_HANDSHAKE")
            }
            return
        }

        enum AuthSnapshot {
            case authenticated(peerId: String)
            case unauthenticated(nonce: String)
            case missingOrRejected
        }

        let state: AuthSnapshot = bleQueue.sync {
            guard let session = sessions[centralId], !session.isRejected else { return .missingOrRejected }
            session.lastActivityUptime = ProcessInfo.processInfo.systemUptime
            if session.isAuthenticated, let peerId = session.peerId {
                return .authenticated(peerId: peerId)
            }
            return .unauthenticated(nonce: session.nonce)
        }

        switch state {
        case .missingOrRejected:
            return
        case .unauthenticated(let nonce):
            await handleUnauthenticatedEnvelope(envelope, centralId: centralId, nonce: nonce)
        case .authenticated(let peerId):
            handleAuthenticatedEnvelope(envelope, centralId: centralId, peerId: peerId)
        }
    }

    private func handleUnauthenticatedEnvelope(_ envelope: FlowSyncEnvelope, centralId: UUID, nonce: String) async {
        let expectedUidHash = bleQueue.sync { ownerUid.map { FlowSyncSecurity.computeUidHash(ownerUid: $0) } ?? "" }
        let serverName = bleQueue.sync { displayName }
        let serverMac = bleQueue.sync { macAddress }
        let serverDeviceId = await security.localDeviceId()
        let revision = bleQueue.sync { currentRevision }

        switch envelope.payload {
        case .pairRequest(let request):
            let result = await security.processPairingRequest(
                request,
                expectedUidHash: expectedUidHash,
                serverName: serverName,
                serverMacAddress: serverMac
            )
            switch result {
            case .rejected(let confirm, let closeCode):
                let confirmEnv = FlowSyncEnvelope(
                    replyTo: envelope.msgId,
                    senderId: serverDeviceId,
                    stateRevision: revision,
                    payload: .pairConfirm(confirm)
                )
                let confirmData = try? encoder.encode(confirmEnv)
                let reason = confirm.reason ?? "PAIRING_REJECTED"
                bleQueue.async { [weak self] in
                    guard let self, let session = self.sessions[centralId] else { return }
                    if let confirmData {
                        self.enqueueLocked(
                            data: confirmData,
                            messageType: .pairConfirm,
                            stateRevision: revision,
                            hasQueueWindow: false,
                            highPriority: true,
                            session: session
                        )
                        self.drainTxQueueLocked(for: session)
                    }
                    session.isRejected = true
                    self.continuation.yield(.pairingAttemptFailed(reason: reason))
                    self.continuation.yield(.authenticationRejected(code: closeCode, reason: reason))
                    self.bleQueue.asyncAfter(deadline: .now() + .milliseconds(300)) { [weak self] in
                        self?.removeSessionLocked(centralId: centralId, reason: reason)
                    }
                }

            case .accepted(let confirm, let peer):
                let confirmEnv = FlowSyncEnvelope(
                    replyTo: envelope.msgId,
                    senderId: serverDeviceId,
                    stateRevision: revision,
                    payload: .pairConfirm(confirm)
                )
                let confirmData = try? encoder.encode(confirmEnv)
                let provider = bleQueue.sync { snapshotProvider }
                let snap = await provider()
                await promoteBleSession(
                    centralId: centralId,
                    peer: peer,
                    peerName: peer.peerName,
                    nonce: nonce,
                    replyTo: envelope.msgId,
                    preAuthData: confirmData,
                    snapshot: snap
                )
            }

        case .authResponse(let response):
            let result = await security.verifyAuthResponse(
                response,
                nonce: nonce,
                expectedUidHash: expectedUidHash
            )
            switch result {
            case .rejected(let closeCode, let reason):
                bleQueue.async { [weak self] in
                    guard let self, let session = self.sessions[centralId] else { return }
                    session.isRejected = true
                    self.continuation.yield(.authenticationRejected(code: closeCode, reason: reason))
                    self.removeSessionLocked(centralId: centralId, reason: reason)
                }

            case .authenticated(let peer):
                let provider = bleQueue.sync { snapshotProvider }
                let snap = await provider()
                let resolvedName = response.deviceName.isEmpty ? peer.peerName : response.deviceName
                await promoteBleSession(
                    centralId: centralId,
                    peer: peer,
                    peerName: resolvedName,
                    nonce: nonce,
                    replyTo: envelope.msgId,
                    preAuthData: nil,
                    snapshot: snap
                )
            }

        default:
            bleQueue.async { [weak self] in
                guard let self, let session = self.sessions[centralId] else { return }
                session.isRejected = true
                self.continuation.yield(.authenticationRejected(code: FlowSyncConstants.closeCodeUnauthorized, reason: "UNAUTHENTICATED_MESSAGE"))
                self.removeSessionLocked(centralId: centralId, reason: "UNAUTHENTICATED_MESSAGE")
            }
        }
    }

    private func promoteBleSession(
        centralId: UUID,
        peer: PairedPeerRecord,
        peerName: String,
        nonce: String,
        replyTo: String?,
        preAuthData: Data?,
        snapshot: PlaybackStateSnapshot
    ) async {
        let serverDeviceId = await security.localDeviceId()
        let bleCrypto = try? FlowSyncBleCrypto(
            sharedSecretBase64: peer.sharedSecret,
            challengeNonce: nonce,
            isServer: true
        )

        bleQueue.async { [weak self] in
            guard let self, let session = self.sessions[centralId], !session.isRejected else { return }

            let duplicateIds = self.sessions.values
                .filter { $0.central.identifier != centralId && $0.peerId == peer.peerDeviceId }
                .map(\.central.identifier)
            for dupId in duplicateIds {
                self.removeSessionLocked(centralId: dupId, reason: "REPLACED_BY_NEW_SESSION")
            }

            session.authTimeoutWorkItem?.cancel()
            session.authTimeoutWorkItem = nil
            session.isAuthenticated = true
            session.peerId = peer.peerDeviceId
            session.peerName = peerName
            session.sharedSecret = peer.sharedSecret
            self.continuation.yield(.bleStatusChanged(.connected))

            if let preAuthData {
                self.enqueueLocked(
                    data: preAuthData,
                    messageType: .pairConfirm,
                    stateRevision: self.currentRevision,
                    hasQueueWindow: false,
                    highPriority: true,
                    session: session
                )
            }

            let caps = FlowSyncCapabilities(
                supportsBtHandoff: self.capabilities.supportsBtHandoff,
                canToggleBluetoothPower: self.capabilities.canToggleBluetoothPower,
                supportsWol: self.capabilities.supportsWol,
                supportsLossless: self.capabilities.supportsLossless,
                supportsBleTransport: true,
                supportsAssetTransfer: true,
                bleL2capPsm: self.publishedL2capPsm > 0 ? UInt16(self.publishedL2capPsm) : nil
            )
            let authOk = FlowSyncEnvelope(
                replyTo: replyTo,
                senderId: serverDeviceId,
                stateRevision: self.currentRevision,
                payload: .authOk(AuthOkPayload(stateSnapshot: snapshot, capabilities: caps))
            )
            if let authOkData = try? self.encoder.encode(authOk) {
                self.enqueueLocked(
                    data: authOkData,
                    messageType: .authOk,
                    stateRevision: self.currentRevision,
                    hasQueueWindow: snapshot.queueWindow != nil,
                    highPriority: true,
                    session: session
                )
            }
            // Enable E2EE for all subsequent messages after auth_ok has been enqueued unencrypted.
            session.crypto = bleCrypto
            self.drainTxQueueLocked(for: session)

            self.continuation.yield(.peerConnected(peerId: peer.peerDeviceId, peerName: peerName, capabilities: caps))
            self.continuation.yield(.stateChanged(.connected(peerId: peer.peerDeviceId, peerName: peerName)))
        }
    }

    private func handleAuthenticatedEnvelope(_ envelope: FlowSyncEnvelope, centralId: UUID, peerId: String) {
        bleQueue.async { [weak self] in
            guard let self, let session = self.sessions[centralId], session.isAuthenticated else { return }
            switch envelope.payload {
            case .ping(let ping):
                let pong = FlowSyncEnvelope(
                    replyTo: envelope.msgId,
                    senderId: self.localDeviceIdCache,
                    stateRevision: self.currentRevision,
                    payload: .pong(PongPayload(
                        clientTimeMs: ping.clientTimeMs,
                        serverTimeMs: Int64(Date().timeIntervalSince1970 * 1000)
                    ))
                )
                if let pongData = try? self.encoder.encode(pong) {
                    self.enqueueLocked(
                        data: pongData,
                        messageType: .pong,
                        stateRevision: self.currentRevision,
                        hasQueueWindow: false,
                        highPriority: true,
                        session: session
                    )
                    self.drainTxQueueLocked(for: session)
                }
            case .pong:
                if let replyTo = envelope.replyTo, let sentUptime = session.pendingPings.removeValue(forKey: replyTo) {
                    let rttMs = max(0, (ProcessInfo.processInfo.systemUptime - sentUptime) * 1000.0)
                    self.continuation.yield(.rttUpdated(peerId: peerId, rttMs: rttMs))
                }
            default:
                break
            }
            self.continuation.yield(.messageReceived(peerId: peerId, envelope: envelope))
        }
    }
}

// MARK: - CBPeripheralManagerDelegate

extension FlowSyncBleServer: CBPeripheralManagerDelegate {
    public func peripheralManagerDidUpdateState(_ peripheral: CBPeripheralManager) {
        switch peripheral.state {
        case .poweredOn:
            if isStarted {
                setupServiceIfNeededLocked()
            }
        case .poweredOff, .resetting:
            peripheral.stopAdvertising()
            if publishedL2capPsm != 0 {
                peripheral.unpublishL2CAPChannel(publishedL2capPsm)
                publishedL2capPsm = 0
            }
            closeL2capChannelsLocked(reason: "BLUETOOTH_POWER_OFF")
            isServiceAdded = false
            cleanupAllSessionsLocked(reason: "BLUETOOTH_POWER_OFF")
            continuation.yield(.bleStatusChanged(.bluetoothOff))
        case .unauthorized:
            continuation.yield(.bleStatusChanged(.unauthorized))
            continuation.yield(.stateChanged(.failed("Нет доступа к Bluetooth")))
        default:
            break
        }
    }

    public func peripheralManager(_ peripheral: CBPeripheralManager, didAdd service: CBService, error: Error?) {
        if let error {
            continuation.yield(.stateChanged(.failed("BLE GATT error: \(error.localizedDescription)")))
            return
        }
        isServiceAdded = true
        if publishedL2capPsm == 0 {
            peripheral.publishL2CAPChannel(withEncryption: false)
        }
        if isStarted && peripheral.state == .poweredOn {
            restartAdvertisingLocked()
        }
    }

    public func peripheralManager(_ peripheral: CBPeripheralManager, didPublishL2CAPChannel PSM: CBL2CAPPSM, error: Error?) {
        if error == nil {
            publishedL2capPsm = PSM
        }
    }

    public func peripheralManager(_ peripheral: CBPeripheralManager, didUnpublishL2CAPChannel PSM: CBL2CAPPSM, error: Error?) {
        if publishedL2capPsm == PSM {
            publishedL2capPsm = 0
        }
    }

    public func peripheralManager(_ peripheral: CBPeripheralManager, didOpen channel: CBL2CAPChannel?, error: Error?) {
        guard error == nil, let channel else { return }
        let session = FlowSyncMacL2capSession(
            channel: channel,
            helloValidator: { [weak self] frameType, flags, body in
                self?.validateL2capHello(frameType: frameType, flags: flags, body: body)
            },
            onAuthenticated: { [weak self] peerId, l2capSession in
                self?.bleQueue.async { [weak self] in
                    guard let self else { return }
                    if let existing = self.l2capSessionByPeerId[peerId], existing !== l2capSession {
                        existing.close(reason: "REPLACED_BY_NEW_L2CAP")
                    }
                    self.l2capSessionByPeerId[peerId] = l2capSession
                }
            },
            onAssetReceived: { [weak self] peerId, meta, data in
                self?.continuation.yield(.l2capAssetReceived(peerId: peerId, meta: meta, data: data))
            },
            onAssetError: { [weak self] peerId, requestId, reason in
                self?.continuation.yield(.l2capAssetFailed(peerId: peerId, requestId: requestId, reason: reason))
            },
            onClosed: { [weak self] l2capSession, _ in
                self?.bleQueue.async { [weak self] in
                    guard let self else { return }
                    self.l2capSessions.removeValue(forKey: ObjectIdentifier(l2capSession))
                    if let pid = l2capSession.peerId, self.l2capSessionByPeerId[pid] === l2capSession {
                        self.l2capSessionByPeerId.removeValue(forKey: pid)
                    }
                }
            }
        )
        l2capSessions[ObjectIdentifier(session)] = session
        session.start()
    }

    public func peripheralManager(_ peripheral: CBPeripheralManager, didReceiveRead request: CBATTRequest) {
        guard request.characteristic.uuid == infoUUID else {
            peripheral.respond(to: request, withResult: .attributeNotFound)
            return
        }
        let uidHash = ownerUid.map { FlowSyncSecurity.computeUidHash(ownerUid: $0) } ?? ""
        let info = FlowSyncBleInfoPayload(
            v: 2,
            id: localDeviceIdCache,
            name: displayName,
            uidHash: uidHash,
            mac: macAddress,
            lanPort: lanPort,
            l2capPsm: publishedL2capPsm > 0 ? UInt16(publishedL2capPsm) : nil
        )
        guard let data = try? encoder.encode(info) else {
            peripheral.respond(to: request, withResult: .unlikelyError)
            return
        }
        if request.offset > data.count {
            peripheral.respond(to: request, withResult: .invalidOffset)
            return
        }
        request.value = data.subdata(in: request.offset..<data.count)
        peripheral.respond(to: request, withResult: .success)
    }

    public func peripheralManager(_ peripheral: CBPeripheralManager, central: CBCentral, didSubscribeTo characteristic: CBCharacteristic) {
        guard characteristic.uuid == txUUID else { return }
        let centralId = central.identifier
        removeSessionLocked(centralId: centralId, reason: "RESUBSCRIBED")

        let nonce = FlowSyncSecurity.generateNonce()
        let session = CentralSession(central: central, nonce: nonce)
        sessions[centralId] = session

        let timeoutWork = DispatchWorkItem { [weak self] in
            guard let self, let current = self.sessions[centralId], !current.isAuthenticated else { return }
            current.isRejected = true
            self.removeSessionLocked(centralId: centralId, reason: "AUTH_TIMEOUT")
        }
        session.authTimeoutWorkItem = timeoutWork
        bleQueue.asyncAfter(deadline: .now() + .seconds(15), execute: timeoutWork)

        let deviceId = localDeviceIdCache
        let challenge = FlowSyncEnvelope(
            senderId: deviceId,
            stateRevision: currentRevision,
            payload: .authChallenge(AuthChallengePayload(nonce: nonce, serverDeviceId: deviceId))
        )
        if let data = try? encoder.encode(challenge) {
            enqueueLocked(
                data: data,
                messageType: .authChallenge,
                stateRevision: currentRevision,
                hasQueueWindow: false,
                highPriority: true,
                session: session
            )
            drainTxQueueLocked(for: session)
        }
    }

    public func peripheralManager(_ peripheral: CBPeripheralManager, central: CBCentral, didUnsubscribeFrom characteristic: CBCharacteristic) {
        guard characteristic.uuid == txUUID else { return }
        removeSessionLocked(centralId: central.identifier, reason: "BLE_UNSUBSCRIBED")
    }

    public func peripheralManager(_ peripheral: CBPeripheralManager, didReceiveWrite requests: [CBATTRequest]) {
        guard let first = requests.first else { return }
        let validRequests = requests.filter { $0.characteristic.uuid == rxUUID && $0.value != nil }
        guard !validRequests.isEmpty else {
            peripheral.respond(to: first, withResult: .attributeNotFound)
            return
        }

        // CoreBluetooth requires responding once to the first request in the array.
        peripheral.respond(to: first, withResult: .success)

        for req in validRequests {
            guard let value = req.value else { continue }
            let centralId = req.central.identifier
            guard let session = sessions[centralId], !session.isRejected else { continue }
            do {
                if let messageData = try session.reassembler.feed(value, crypto: session.crypto) {
                    Task { [weak self] in
                        await self?.handleIncomingMessageData(messageData, centralId: centralId)
                    }
                }
            } catch {
                session.isRejected = true
                removeSessionLocked(centralId: centralId, reason: "BLE_DECRYPT_OR_DECOMPRESS_ERROR")
            }
        }
    }

    public func peripheralManagerIsReady(toUpdateSubscribers peripheral: CBPeripheralManager) {
        for session in sessions.values where !session.txQueue.isEmpty {
            drainTxQueueLocked(for: session)
        }
    }
}
