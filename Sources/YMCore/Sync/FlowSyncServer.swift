import Foundation
import Network

/// Local WebSocket server (`NWListener` + `NWProtocolWebSocket`) advertising `_flowsync._tcp.` via Bonjour.
/// Handles PIN pairing, HMAC-SHA256 challenge-response, heartbeat RTT measurement, and JSON message framing.
public actor FlowSyncServer: FlowSyncTransport {
    public nonisolated let events: AsyncStream<FlowSyncTransportEvent>
    private nonisolated let continuation: AsyncStream<FlowSyncTransportEvent>.Continuation

    private let security: FlowSyncSecurity
    private let queue = DispatchQueue(label: "com.flow.yandexmusic.flowsync.server", qos: .userInitiated)
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()

    private var listener: NWListener?
    private var connections: [UUID: ConnectionContext] = [:]
    private var heartbeatTask: Task<Void, Never>?

    private var displayName: String
    private var ownerUid: String?
    private var macAddress: String?
    private var advertiseBonjour: Bool
    private var requestedPort: NWEndpoint.Port
    private var pingIntervalSeconds: TimeInterval
    private var authTimeoutSeconds: TimeInterval
    private var capabilities: FlowSyncCapabilities
    private var snapshotProvider: @Sendable () async -> PlaybackStateSnapshot
    private var currentRevision: Int64 = 0
    private var localDeviceIdCache: String?

    private struct ConnectionContext {
        let id: UUID
        let connection: NWConnection
        let nonce: String
        var isAuthenticated: Bool = false
        var peerId: String?
        var peerName: String?
        var pendingPings: [String: TimeInterval] = [:]
        var authTimeoutTask: Task<Void, Never>?
    }

    public init(
        security: FlowSyncSecurity = .shared,
        displayName: String = Host.current().localizedName ?? "Mac",
        ownerUid: String? = nil,
        macAddress: String? = FlowSyncSecurity.localMacAddress(),
        port: UInt16 = 0,
        advertiseBonjour: Bool = true,
        pingIntervalSeconds: TimeInterval = 15,
        authTimeoutSeconds: TimeInterval = 15,
        capabilities: FlowSyncCapabilities = FlowSyncCapabilities(
            supportsBtHandoff: true,
            canToggleBluetoothPower: true,
            supportsWol: true,
            supportsLossless: true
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
        self.requestedPort = port == 0 ? .any : (NWEndpoint.Port(rawValue: port) ?? .any)
        self.advertiseBonjour = advertiseBonjour
        self.pingIntervalSeconds = pingIntervalSeconds
        self.authTimeoutSeconds = authTimeoutSeconds
        self.capabilities = capabilities
        self.snapshotProvider = snapshotProvider
    }

    deinit {
        continuation.finish()
    }

    // MARK: - Configuration & TXT Records

    public static func buildTXTEntries(
        deviceId: String,
        displayName: String,
        uidHash: String,
        macAddress: String?
    ) -> [String: String] {
        var entries: [String: String] = [
            "v": String(FlowSyncConstants.protocolVersion),
            "id": deviceId,
            "name": displayName,
            "platform": "macos",
            "uidHash": uidHash
        ]
        if let macAddress, !macAddress.isEmpty {
            entries["mac"] = macAddress
        }
        return entries
    }

    public static func buildTXTRecord(
        deviceId: String,
        displayName: String,
        uidHash: String,
        macAddress: String?
    ) -> NWTXTRecord {
        let entries = buildTXTEntries(
            deviceId: deviceId,
            displayName: displayName,
            uidHash: uidHash,
            macAddress: macAddress
        )
        var record = NWTXTRecord()
        for (key, value) in entries {
            record[key] = value
        }
        return record
    }

    public var listeningPort: UInt16? {
        listener?.port?.rawValue
    }

    public var connectedPeerIds: [String] {
        connections.values.compactMap { $0.isAuthenticated ? $0.peerId : nil }
    }

    public func updateLocalContext(
        ownerUid: String?,
        displayName: String? = nil,
        macAddress: String? = nil
    ) async {
        self.ownerUid = ownerUid
        if let displayName {
            self.displayName = displayName
        }
        if let macAddress {
            self.macAddress = macAddress
        }
        await refreshBonjourService()
    }

    public func updateCapabilities(_ capabilities: FlowSyncCapabilities) {
        self.capabilities = capabilities
    }

    public func updateStateRevision(_ revision: Int64) {
        self.currentRevision = max(self.currentRevision, revision)
    }

    public func setSnapshotProvider(_ provider: @escaping @Sendable () async -> PlaybackStateSnapshot) {
        self.snapshotProvider = provider
    }

    // MARK: - FlowSyncTransport Lifecycle

    public func start() async throws {
        if listener != nil {
            return
        }

        continuation.yield(.stateChanged(.starting))
        let deviceId = await resolveDeviceId()

        let wsOptions = NWProtocolWebSocket.Options()
        wsOptions.autoReplyPing = true
        wsOptions.maximumMessageSize = 2 * 1024 * 1024

        let parameters = NWParameters.tcp
        parameters.includePeerToPeer = true
        parameters.defaultProtocolStack.applicationProtocols.insert(wsOptions, at: 0)

        let newListener = try NWListener(using: parameters, on: requestedPort)
        if advertiseBonjour {
            let uidHash = ownerUid.map { FlowSyncSecurity.computeUidHash(ownerUid: $0) } ?? ""
            let txt = Self.buildTXTRecord(
                deviceId: deviceId,
                displayName: displayName,
                uidHash: uidHash,
                macAddress: macAddress
            )
            let serviceName = "\(displayName) (\(deviceId.prefix(6)))"
            newListener.service = NWListener.Service(
                name: serviceName,
                type: FlowSyncConstants.serviceType,
                domain: nil,
                txtRecord: txt
            )
        }

        newListener.stateUpdateHandler = { [weak self] state in
            Task {
                await self?.handleListenerState(state)
            }
        }

        newListener.newConnectionHandler = { [weak self] connection in
            Task {
                await self?.acceptConnection(connection)
            }
        }

        self.listener = newListener
        newListener.start(queue: queue)
        startHeartbeatLoop()
    }

    public func stop() async {
        heartbeatTask?.cancel()
        heartbeatTask = nil

        for ctx in connections.values {
            ctx.authTimeoutTask?.cancel()
            ctx.connection.cancel()
        }
        connections.removeAll()

        listener?.stateUpdateHandler = nil
        listener?.newConnectionHandler = nil
        listener?.cancel()
        listener = nil

        continuation.yield(.stateChanged(.stopped))
    }

    public func send(_ envelope: FlowSyncEnvelope, to peerId: String? = nil) async throws {
        guard listener != nil else {
            throw FlowSyncTransportError.notRunning
        }

        let targets: [ConnectionContext]
        if let peerId {
            targets = connections.values.filter { $0.isAuthenticated && $0.peerId == peerId }
        } else {
            targets = connections.values.filter { $0.isAuthenticated }
        }

        guard !targets.isEmpty else {
            throw FlowSyncTransportError.peerNotConnected(peerId)
        }

        let data = try encodeEnvelope(envelope)
        for ctx in targets {
            sendFrame(data, on: ctx.connection)
        }
    }

    public func disconnectPeer(_ peerId: String, code: UInt16, reason: String?) async {
        let matching = connections.values.filter { $0.peerId == peerId }
        for ctx in matching {
            await closeConnection(id: ctx.id, code: code, reason: reason)
        }
    }

    /// Sends a `ping` to all authenticated peers and records monotonic timestamps for RTT measurement.
    public func sendHeartbeatPing() async {
        let nowUptime = ProcessInfo.processInfo.systemUptime
        let clientTimeMs = Int64(Date().timeIntervalSince1970 * 1000)
        let deviceId = await resolveDeviceId()

        for (connId, ctx) in connections where ctx.isAuthenticated {
            let envelope = FlowSyncEnvelope(
                senderId: deviceId,
                stateRevision: currentRevision,
                payload: .ping(PingPayload(clientTimeMs: clientTimeMs))
            )
            guard let data = try? encodeEnvelope(envelope) else { continue }
            var updated = ctx
            updated.pendingPings[envelope.msgId] = nowUptime
            if updated.pendingPings.count > 16 {
                let oldestKeys = updated.pendingPings.sorted { $0.value < $1.value }.prefix(updated.pendingPings.count - 16).map(\.key)
                for key in oldestKeys {
                    updated.pendingPings.removeValue(forKey: key)
                }
            }
            connections[connId] = updated
            sendFrame(data, on: ctx.connection)
        }
    }

    // MARK: - Internal Listener & Connection Handling

    private func resolveDeviceId() async -> String {
        if let localDeviceIdCache {
            return localDeviceIdCache
        }
        let id = await security.localDeviceId()
        localDeviceIdCache = id
        return id
    }

    private func refreshBonjourService() async {
        guard advertiseBonjour, let listener else { return }
        let deviceId = await resolveDeviceId()
        let uidHash = ownerUid.map { FlowSyncSecurity.computeUidHash(ownerUid: $0) } ?? ""
        let txt = Self.buildTXTRecord(
            deviceId: deviceId,
            displayName: displayName,
            uidHash: uidHash,
            macAddress: macAddress
        )
        let serviceName = "\(displayName) (\(deviceId.prefix(6)))"
        listener.service = NWListener.Service(
            name: serviceName,
            type: FlowSyncConstants.serviceType,
            domain: nil,
            txtRecord: txt
        )
    }

    private func handleListenerState(_ state: NWListener.State) {
        switch state {
        case .ready:
            if let port = listener?.port?.rawValue {
                continuation.yield(.stateChanged(.listening(port: port)))
            }
        case .failed(let error):
            continuation.yield(.stateChanged(.failed(error.localizedDescription)))
        case .cancelled:
            continuation.yield(.stateChanged(.stopped))
        default:
            break
        }
    }

    private func acceptConnection(_ connection: NWConnection) {
        let connId = UUID()
        let nonce = FlowSyncSecurity.generateNonce()
        let ctx = ConnectionContext(id: connId, connection: connection, nonce: nonce)
        connections[connId] = ctx

        connection.stateUpdateHandler = { [weak self] state in
            Task {
                await self?.handleConnectionState(id: connId, state: state)
            }
        }
        connection.start(queue: queue)
    }

    private func handleConnectionState(id: UUID, state: NWConnection.State) async {
        switch state {
        case .ready:
            guard var ctx = connections[id] else { return }
            receiveNextMessage(connectionId: id, connection: ctx.connection)
            let deviceId = await resolveDeviceId()
            let challenge = FlowSyncEnvelope(
                senderId: deviceId,
                stateRevision: currentRevision,
                payload: .authChallenge(AuthChallengePayload(nonce: ctx.nonce, serverDeviceId: deviceId))
            )
            if let data = try? encodeEnvelope(challenge) {
                sendFrame(data, on: ctx.connection)
            }
            if ctx.authTimeoutTask == nil {
                let timeoutSeconds = authTimeoutSeconds
                ctx.authTimeoutTask = Task { [weak self] in
                    try? await Task.sleep(for: .seconds(timeoutSeconds))
                    guard !Task.isCancelled else { return }
                    await self?.handleAuthTimeout(connectionId: id)
                }
                connections[id] = ctx
            }
        case .failed(let error):
            cleanupConnection(id: id, reason: error.localizedDescription)
        case .cancelled:
            cleanupConnection(id: id, reason: nil)
        default:
            break
        }
    }

    private func handleAuthTimeout(connectionId: UUID) async {
        guard let ctx = connections[connectionId], !ctx.isAuthenticated else { return }
        await closeConnection(id: connectionId, code: FlowSyncConstants.closeCodeAuthTimeout, reason: "AUTH_TIMEOUT")
    }

    private nonisolated func receiveNextMessage(connectionId: UUID, connection: NWConnection) {
        connection.receiveMessage { [weak self] content, contentContext, _, error in
            guard let self else { return }
            Task {
                if let error {
                    await self.cleanupConnection(id: connectionId, reason: error.localizedDescription)
                    return
                }

                if let wsMetadata = contentContext?.protocolMetadata(definition: NWProtocolWebSocket.definition) as? NWProtocolWebSocket.Metadata {
                    if wsMetadata.opcode == .close {
                        await self.cleanupConnection(id: connectionId, reason: "PEER_CLOSED")
                        return
                    }
                }

                if let content, !content.isEmpty {
                    await self.handleReceivedData(content, connectionId: connectionId)
                }

                await self.continueReceivingIfOpen(connectionId: connectionId)
            }
        }
    }

    private func continueReceivingIfOpen(connectionId: UUID) {
        guard let ctx = connections[connectionId] else { return }
        receiveNextMessage(connectionId: connectionId, connection: ctx.connection)
    }

    private func handleReceivedData(_ data: Data, connectionId: UUID) async {
        guard let ctx = connections[connectionId] else { return }
        let envelope: FlowSyncEnvelope
        do {
            envelope = try decoder.decode(FlowSyncEnvelope.self, from: data)
        } catch {
            if ctx.isAuthenticated {
                let deviceId = await resolveDeviceId()
                let errEnv = FlowSyncEnvelope(
                    replyTo: nil,
                    senderId: deviceId,
                    stateRevision: currentRevision,
                    payload: .error(ErrorPayload(code: "DECODE_ERROR", message: error.localizedDescription, recoverable: true))
                )
                if let errData = try? encodeEnvelope(errEnv) {
                    sendFrame(errData, on: ctx.connection)
                }
            } else {
                await closeConnection(id: connectionId, code: FlowSyncConstants.closeCodeUnauthorized, reason: "INVALID_HANDSHAKE")
            }
            return
        }

        if !ctx.isAuthenticated {
            await handleUnauthenticatedMessage(envelope, connectionId: connectionId)
            return
        }

        guard let peerId = ctx.peerId else { return }

        switch envelope.payload {
        case .ping(let ping):
            let deviceId = await resolveDeviceId()
            let pong = FlowSyncEnvelope(
                replyTo: envelope.msgId,
                senderId: deviceId,
                stateRevision: currentRevision,
                payload: .pong(PongPayload(
                    clientTimeMs: ping.clientTimeMs,
                    serverTimeMs: Int64(Date().timeIntervalSince1970 * 1000)
                ))
            )
            if let pongData = try? encodeEnvelope(pong) {
                sendFrame(pongData, on: ctx.connection)
            }

        case .pong:
            if let replyTo = envelope.replyTo, let sentUptime = ctx.pendingPings[replyTo] {
                let rttMs = max(0, (ProcessInfo.processInfo.systemUptime - sentUptime) * 1000.0)
                var updated = ctx
                updated.pendingPings.removeValue(forKey: replyTo)
                connections[connectionId] = updated
                continuation.yield(.rttUpdated(peerId: peerId, rttMs: rttMs))
            }

        default:
            break
        }

        continuation.yield(.messageReceived(peerId: peerId, envelope: envelope))
    }

    private func handleUnauthenticatedMessage(_ envelope: FlowSyncEnvelope, connectionId: UUID) async {
        guard let ctx = connections[connectionId] else { return }
        let expectedUidHash = ownerUid.map { FlowSyncSecurity.computeUidHash(ownerUid: $0) } ?? ""
        let serverDeviceId = await resolveDeviceId()

        switch envelope.payload {
        case .pairRequest(let request):
            let result = await security.processPairingRequest(
                request,
                expectedUidHash: expectedUidHash,
                serverName: displayName,
                serverMacAddress: macAddress
            )
            switch result {
            case .rejected(let confirm, let closeCode):
                let confirmEnv = FlowSyncEnvelope(
                    replyTo: envelope.msgId,
                    senderId: serverDeviceId,
                    stateRevision: currentRevision,
                    payload: .pairConfirm(confirm)
                )
                if let confirmData = try? encodeEnvelope(confirmEnv) {
                    sendFrame(confirmData, on: ctx.connection)
                }
                let reason = confirm.reason ?? "PAIRING_REJECTED"
                continuation.yield(.pairingAttemptFailed(reason: reason))
                continuation.yield(.authenticationRejected(code: closeCode, reason: reason))
                await closeConnection(id: connectionId, code: closeCode, reason: reason)

            case .accepted(let confirm, let peer):
                let confirmEnv = FlowSyncEnvelope(
                    replyTo: envelope.msgId,
                    senderId: serverDeviceId,
                    stateRevision: currentRevision,
                    payload: .pairConfirm(confirm)
                )
                if let confirmData = try? encodeEnvelope(confirmEnv) {
                    sendFrame(confirmData, on: ctx.connection)
                }
                await promoteConnectionToAuthenticated(
                    connectionId: connectionId,
                    peerId: peer.peerDeviceId,
                    peerName: peer.peerName,
                    replyTo: envelope.msgId
                )
            }

        case .authResponse(let response):
            let result = await security.verifyAuthResponse(
                response,
                nonce: ctx.nonce,
                expectedUidHash: expectedUidHash
            )
            switch result {
            case .rejected(let closeCode, let reason):
                continuation.yield(.authenticationRejected(code: closeCode, reason: reason))
                await closeConnection(id: connectionId, code: closeCode, reason: reason)

            case .authenticated(let peer):
                await promoteConnectionToAuthenticated(
                    connectionId: connectionId,
                    peerId: peer.peerDeviceId,
                    peerName: response.deviceName.isEmpty ? peer.peerName : response.deviceName,
                    replyTo: envelope.msgId
                )
            }

        default:
            continuation.yield(.authenticationRejected(code: FlowSyncConstants.closeCodeUnauthorized, reason: "UNAUTHENTICATED_MESSAGE"))
            await closeConnection(id: connectionId, code: FlowSyncConstants.closeCodeUnauthorized, reason: "UNAUTHENTICATED_MESSAGE")
        }
    }

    private func promoteConnectionToAuthenticated(
        connectionId: UUID,
        peerId: String,
        peerName: String,
        replyTo: String?
    ) async {
        let duplicateIds = connections.values
            .filter { $0.id != connectionId && $0.peerId == peerId }
            .map(\.id)
        for oldId in duplicateIds {
            cleanupConnection(id: oldId, reason: "REPLACED_BY_NEW_SESSION")
        }

        guard var ctx = connections[connectionId] else { return }
        ctx.authTimeoutTask?.cancel()
        ctx.authTimeoutTask = nil
        ctx.isAuthenticated = true
        ctx.peerId = peerId
        ctx.peerName = peerName
        connections[connectionId] = ctx

        let serverDeviceId = await resolveDeviceId()
        let snapshot = await snapshotProvider()
        let authOk = FlowSyncEnvelope(
            replyTo: replyTo,
            senderId: serverDeviceId,
            stateRevision: currentRevision,
            payload: .authOk(AuthOkPayload(stateSnapshot: snapshot, capabilities: capabilities))
        )
        if let data = try? encodeEnvelope(authOk) {
            sendFrame(data, on: ctx.connection)
        }

        continuation.yield(.peerConnected(peerId: peerId, peerName: peerName, capabilities: capabilities))
        continuation.yield(.stateChanged(.connected(peerId: peerId, peerName: peerName)))
    }

    private func sendFrame(_ data: Data, on connection: NWConnection) {
        let metadata = NWProtocolWebSocket.Metadata(opcode: .text)
        let context = NWConnection.ContentContext(identifier: "FlowSyncText", metadata: [metadata])
        connection.send(content: data, contentContext: context, isComplete: true, completion: .contentProcessed { _ in })
    }

    private func closeConnection(id: UUID, code: UInt16, reason: String?) async {
        guard let ctx = connections.removeValue(forKey: id) else { return }
        ctx.authTimeoutTask?.cancel()
        let metadata = NWProtocolWebSocket.Metadata(opcode: .close)
        metadata.closeCode = .privateCode(code)
        let context = NWConnection.ContentContext(identifier: "FlowSyncClose", metadata: [metadata])
        let reasonData = reason?.data(using: .utf8)
        let connection = ctx.connection

        connection.send(content: reasonData, contentContext: context, isComplete: true, completion: .contentProcessed { _ in
            connection.cancel()
        })

        if ctx.isAuthenticated {
            continuation.yield(.peerDisconnected(peerId: ctx.peerId, reason: reason))
            emitPostDisconnectState()
        }
    }

    private func cleanupConnection(id: UUID, reason: String?) {
        guard let ctx = connections.removeValue(forKey: id) else { return }
        ctx.authTimeoutTask?.cancel()
        ctx.connection.stateUpdateHandler = nil
        ctx.connection.cancel()
        if ctx.isAuthenticated {
            continuation.yield(.peerDisconnected(peerId: ctx.peerId, reason: reason))
            emitPostDisconnectState()
        }
    }

    private func emitPostDisconnectState() {
        if let active = connections.values.first(where: { $0.isAuthenticated }),
           let peerId = active.peerId,
           let peerName = active.peerName {
            continuation.yield(.stateChanged(.connected(peerId: peerId, peerName: peerName)))
        } else if let port = listener?.port?.rawValue {
            continuation.yield(.stateChanged(.listening(port: port)))
        } else {
            continuation.yield(.stateChanged(.stopped))
        }
    }

    private func startHeartbeatLoop() {
        heartbeatTask?.cancel()
        let interval = pingIntervalSeconds
        guard interval > 0 else { return }

        heartbeatTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(interval))
                guard !Task.isCancelled else { break }
                await self?.sendHeartbeatPing()
            }
        }
    }

    private func encodeEnvelope(_ envelope: FlowSyncEnvelope) throws -> Data {
        try encoder.encode(envelope)
    }
}
