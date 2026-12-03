import Foundation

/// Hybrid macOS transport combining `FlowSyncServer` (LAN WebSocket) and `FlowSyncBleServer` (BLE GATT).
/// Prioritizes LAN over BLE, switches seamlessly without dropping the FlowSync session, and deduplicates `msgId`.
public actor CompositeFlowSyncTransport: FlowSyncTransport {
    public nonisolated let events: AsyncStream<FlowSyncTransportEvent>
    private nonisolated let continuation: AsyncStream<FlowSyncTransportEvent>.Continuation

    private let lanTransport: any FlowSyncTransport
    private let bleTransport: any FlowSyncTransport

    private var transportMode: FlowSyncTransportMode = .auto
    private var isStarted: Bool = false
    private var lanForwardTask: Task<Void, Never>?
    private var bleForwardTask: Task<Void, Never>?

    private var peerChannels: [String: Set<FlowSyncChannelKind>] = [:]
    private var activeChannelByPeer: [String: FlowSyncChannelKind] = [:]
    public private(set) var bleStatus: FlowSyncBleServerStatus = .stopped
    private var recentMsgIds: [String] = []
    private var recentMsgIdSet: Set<String> = []
    private static let maxDedupeHistory = 128

    public init(
        lanTransport: any FlowSyncTransport = FlowSyncServer(),
        bleTransport: any FlowSyncTransport = FlowSyncBleServer()
    ) {
        let (stream, continuation) = AsyncStream.makeStream(of: FlowSyncTransportEvent.self)
        self.events = stream
        self.continuation = continuation
        self.lanTransport = lanTransport
        self.bleTransport = bleTransport
    }

    deinit {
        continuation.finish()
    }

    public var hasActiveBleConnection: Bool {
        peerChannels.values.contains { $0.contains(.ble) }
    }

    public func activeChannel(for peerId: String) -> FlowSyncChannelKind {
        activeChannelByPeer[peerId] ?? .none
    }

    public var listeningPort: UInt16? {
        get async {
            await (lanTransport as? FlowSyncServer)?.listeningPort
        }
    }

    public func ensureBonjourRefreshed() async {
        await (lanTransport as? FlowSyncServer)?.ensureBonjourRefreshed()
    }

    public func updateLocalContext(
        ownerUid: String?,
        displayName: String? = nil,
        macAddress: String? = nil
    ) async {
        if let lan = lanTransport as? FlowSyncServer {
            await lan.updateLocalContext(ownerUid: ownerUid, displayName: displayName, macAddress: macAddress)
        }
        let port = await (lanTransport as? FlowSyncServer)?.listeningPort ?? FlowSyncConstants.defaultServerPort
        if let ble = bleTransport as? FlowSyncBleServer {
            await ble.updateLocalContext(
                ownerUid: ownerUid,
                displayName: displayName,
                macAddress: macAddress,
                lanPort: port
            )
        }
    }

    public func updateCapabilities(_ capabilities: FlowSyncCapabilities) async {
        if let lan = lanTransport as? FlowSyncServer {
            await lan.updateCapabilities(capabilities)
        }
        if let ble = bleTransport as? FlowSyncBleServer {
            ble.updateCapabilities(capabilities)
        }
    }

    public func updateStateRevision(_ revision: Int64) async {
        if let lan = lanTransport as? FlowSyncServer {
            await lan.updateStateRevision(revision)
        }
        if let ble = bleTransport as? FlowSyncBleServer {
            ble.updateStateRevision(revision)
        }
    }

    public func setSnapshotProvider(_ provider: @escaping @Sendable () async -> PlaybackStateSnapshot) async {
        if let lan = lanTransport as? FlowSyncServer {
            await lan.setSnapshotProvider(provider)
        }
        if let ble = bleTransport as? FlowSyncBleServer {
            ble.setSnapshotProvider(provider)
        }
    }

    public func setTransportMode(_ mode: FlowSyncTransportMode) async {
        guard transportMode != mode else { return }
        transportMode = mode
        guard isStarted else { return }

        switch mode {
        case .auto:
            try? await lanTransport.start()
            try? await bleTransport.start()
        case .lanOnly:
            await bleTransport.stop()
            try? await lanTransport.start()
        case .bleOnly:
            await lanTransport.stop()
            try? await bleTransport.start()
        }
    }

    public func start() async throws {
        guard !isStarted else { return }
        isStarted = true
        startForwardingLoops()

        var lanError: Error?
        if transportMode != .bleOnly {
            do {
                try await lanTransport.start()
                if let port = await (lanTransport as? FlowSyncServer)?.listeningPort,
                   let ble = bleTransport as? FlowSyncBleServer {
                    ble.updateLanPort(port)
                }
            } catch {
                lanError = error
            }
        }
        if transportMode != .lanOnly {
            try? await bleTransport.start()
        }

        if let lanError, transportMode == .lanOnly {
            throw lanError
        }
    }

    public func stop() async {
        isStarted = false
        lanForwardTask?.cancel()
        lanForwardTask = nil
        bleForwardTask?.cancel()
        bleForwardTask = nil

        await lanTransport.stop()
        await bleTransport.stop()

        peerChannels.removeAll()
        activeChannelByPeer.removeAll()
        recentMsgIds.removeAll()
        recentMsgIdSet.removeAll()
        continuation.yield(.stateChanged(.stopped))
    }

    public func send(_ envelope: FlowSyncEnvelope, to peerId: String? = nil) async throws {
        if let targetPeerId = peerId {
            let channels = peerChannels[targetPeerId] ?? []
            let active = activeChannelByPeer[targetPeerId] ?? preferredChannel(from: channels)
            let order: [FlowSyncChannelKind] = active == .ble ? [.ble, .lan] : [.lan, .ble]
            var lastError: Error?

            for ch in order {
                switch ch {
                case .lan where channels.contains(.lan) && transportMode != .bleOnly:
                    do {
                        try await lanTransport.send(envelope, to: targetPeerId)
                        return
                    } catch {
                        lastError = error
                    }
                case .ble where channels.contains(.ble) && transportMode != .lanOnly:
                    do {
                        try await bleTransport.send(envelope, to: targetPeerId)
                        return
                    } catch {
                        lastError = error
                    }
                default:
                    break
                }
            }
            throw lastError ?? FlowSyncTransportError.peerNotConnected(targetPeerId)
        }

        // Broadcast / unspecified peer: respect activeChannelByPeer first (e.g., if BLE attached over zombie LAN).
        let activeLanPeers = peerChannels.keys.filter {
            activeChannelByPeer[$0] == .lan && peerChannels[$0]?.contains(.lan) == true
        }
        if !activeLanPeers.isEmpty, transportMode != .bleOnly {
            do {
                try await lanTransport.send(envelope, to: nil)
                return
            } catch {
                let hasBle = peerChannels.values.contains { $0.contains(.ble) }
                if hasBle, transportMode != .lanOnly {
                    try await bleTransport.send(envelope, to: nil)
                    return
                }
                throw error
            }
        }
        let activeBlePeers = peerChannels.keys.filter {
            (activeChannelByPeer[$0] == .ble || activeChannelByPeer[$0] == nil) && peerChannels[$0]?.contains(.ble) == true
        }
        if !activeBlePeers.isEmpty, transportMode != .lanOnly {
            try await bleTransport.send(envelope, to: nil)
            return
        }
        let anyLan = peerChannels.values.contains { $0.contains(.lan) }
        if anyLan, transportMode != .bleOnly {
            try await lanTransport.send(envelope, to: nil)
            return
        }
        throw FlowSyncTransportError.peerNotConnected(nil)
    }

    public func closeL2capChannels() async {
        (bleTransport as? FlowSyncBleServer)?.closeL2capChannels()
    }

    public func sendAssetViaL2cap(peerId: String, meta: L2capAssetMeta, rawBytes: Data) async throws -> Bool {
        guard let ble = bleTransport as? FlowSyncBleServer else { return false }
        return try await ble.sendAssetViaL2cap(peerId: peerId, meta: meta, rawBytes: rawBytes)
    }

    public func disconnectPeer(_ peerId: String, code: UInt16, reason: String?) async {
        await lanTransport.disconnectPeer(peerId, code: code, reason: reason)
        await bleTransport.disconnectPeer(peerId, code: code, reason: reason)
    }

    // MARK: - Event Aggregation & Deduplication

    private func startForwardingLoops() {
        lanForwardTask?.cancel()
        bleForwardTask?.cancel()

        lanForwardTask = Task { [weak self] in
            guard let self else { return }
            for await event in lanTransport.events {
                if Task.isCancelled { break }
                await self.handleChildEvent(event, channel: .lan)
            }
        }

        bleForwardTask = Task { [weak self] in
            guard let self else { return }
            for await event in bleTransport.events {
                if Task.isCancelled { break }
                await self.handleChildEvent(event, channel: .ble)
            }
        }
    }

    private func handleChildEvent(_ event: FlowSyncTransportEvent, channel: FlowSyncChannelKind) async {
        switch event {
        case .stateChanged(let st):
            if channel == .lan {
                if case .listening(let port) = st, let ble = bleTransport as? FlowSyncBleServer {
                    ble.updateLanPort(port)
                }
                continuation.yield(.stateChanged(st))
            } else if transportMode == .bleOnly {
                continuation.yield(.stateChanged(st))
            }

        case .peerConnected(let peerId, let peerName, let capabilities):
            var channels = peerChannels[peerId] ?? []
            let wasAlreadyConnected = !channels.isEmpty
            let hadLan = channels.contains(.lan)
            channels.insert(channel)
            peerChannels[peerId] = channels

            if channel == .ble && hadLan {
                // Immediately route traffic over the newly attached BLE channel while probing LAN liveness.
                let channelChanged = activeChannelByPeer[peerId] != .ble
                activeChannelByPeer[peerId] = .ble
                if !wasAlreadyConnected {
                    continuation.yield(.peerConnected(peerId: peerId, peerName: peerName, capabilities: capabilities))
                }
                if channelChanged {
                    continuation.yield(.activeChannelChanged(peerId: peerId, channel: .ble))
                }
                Task { [weak self] in
                    await self?.verifyLanAfterBleAttach(peerId: peerId)
                }
            } else {
                let preferred = preferredChannel(from: channels)
                let channelChanged = activeChannelByPeer[peerId] != preferred
                activeChannelByPeer[peerId] = preferred

                if !wasAlreadyConnected {
                    continuation.yield(.peerConnected(peerId: peerId, peerName: peerName, capabilities: capabilities))
                }
                if channelChanged {
                    continuation.yield(.activeChannelChanged(peerId: peerId, channel: preferred))
                }
            }

        case .peerDisconnected(let peerId, let reason):
            guard let peerId else {
                if peerChannels.isEmpty {
                    continuation.yield(.peerDisconnected(peerId: nil, reason: reason))
                }
                return
            }

            var channels = peerChannels[peerId] ?? []
            channels.remove(channel)
            if channels.isEmpty {
                peerChannels.removeValue(forKey: peerId)
                activeChannelByPeer.removeValue(forKey: peerId)
                continuation.yield(.activeChannelChanged(peerId: peerId, channel: .none))
                continuation.yield(.peerDisconnected(peerId: peerId, reason: reason))
            } else {
                peerChannels[peerId] = channels
                let remaining = preferredChannel(from: channels)
                if activeChannelByPeer[peerId] != remaining {
                    activeChannelByPeer[peerId] = remaining
                    continuation.yield(.activeChannelChanged(peerId: peerId, channel: remaining))
                }
            }

        case .messageReceived(let peerId, let envelope):
            if isDuplicateMsgId(envelope.msgId) {
                return
            }
            continuation.yield(.messageReceived(peerId: peerId, envelope: envelope))

        case .rttUpdated(let peerId, let rttMs):
            if activeChannelByPeer[peerId] == channel || activeChannelByPeer[peerId] == nil {
                continuation.yield(.rttUpdated(peerId: peerId, rttMs: rttMs))
            }

        case .bleStatusChanged(let status):
            bleStatus = status
            continuation.yield(.bleStatusChanged(status))

        case .pairingAttemptFailed, .authenticationRejected, .activeChannelChanged,
             .l2capAssetReceived, .l2capAssetFailed:
            continuation.yield(event)
        }
    }

    private func verifyLanAfterBleAttach(peerId: String) async {
        guard let server = lanTransport as? FlowSyncServer else { return }
        let alive = await server.probePeerLiveness(peerId, timeoutMs: 1500)
        if alive, peerChannels[peerId]?.contains(.lan) == true, transportMode != .bleOnly {
            if activeChannelByPeer[peerId] != .lan {
                activeChannelByPeer[peerId] = .lan
                continuation.yield(.activeChannelChanged(peerId: peerId, channel: .lan))
            }
        }
    }

    private func preferredChannel(from channels: Set<FlowSyncChannelKind>) -> FlowSyncChannelKind {
        if channels.contains(.lan) { return .lan }
        if channels.contains(.ble) { return .ble }
        return .none
    }

    private func isDuplicateMsgId(_ msgId: String) -> Bool {
        if recentMsgIdSet.contains(msgId) {
            return true
        }
        recentMsgIdSet.insert(msgId)
        recentMsgIds.append(msgId)
        if recentMsgIds.count > Self.maxDedupeHistory {
            let evicted = recentMsgIds.removeFirst()
            recentMsgIdSet.remove(evicted)
        }
        return false
    }
}
