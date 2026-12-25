import Testing
import Foundation
import CryptoKit
import IOBluetooth
@testable import YMCore

@Suite("FlowSync v1 Protocol, Security & Server")
struct FlowSyncTests {

    private func makeIsolatedKeychain() -> KeychainManager {
        KeychainManager(service: "com.yandexmusic.mac.tests.flowsync.\(UUID().uuidString)")
    }

    // MARK: - Envelope & DTO Serialization

    @Test("FlowSyncEnvelope encodes and decodes all message types with exact contract keys")
    func testEnvelopeRoundTripAllTypes() throws {
        let track = SyncTrackDTO(
            id: "12345678",
            albumId: "9876",
            title: "Midnight City",
            version: "Remastered",
            artistNames: ["M83"],
            artistIds: ["4321"],
            coverUri: "avatars.yandex.net/get-music-content/123/%%",
            durationMs: 243000,
            hasLyrics: true,
            isLiked: true
        )

        let rotor = RotorSyncDTO(
            isWaveActive: true,
            protocolMode: .auto,
            sessionId: "sess-1",
            batchId: "batch-1",
            context: WaveContextDTO(
                title: "Моя волна",
                subtitle: "Персональный поток",
                seeds: ["user:onyourwave"],
                fallbackStationId: "user:onyourwave"
            ),
            vibe: "energetic",
            activeSavedWaveId: "wave-42",
            excludedTrackIds: ["1", "2"],
            recentSeenTrackIds: ["12345678"]
        )

        let snapshot = PlaybackStateSnapshot(
            activeOwnerId: "mac-1",
            isPlaying: true,
            isBuffering: false,
            positionMs: 45000,
            durationMs: 243000,
            playbackRate: 1.0,
            volume: 0.8,
            isVolumeFixed: false,
            repeatMode: .all,
            isShuffled: true,
            lastPlayActionAtMs: 1732740000000,
            audioOutputInfo: AudioOutputInfoDTO(
                deviceName: "USB DAC",
                transport: .usb,
                codecDisplay: "FLAC",
                sampleRateHz: 96000,
                bitDepth: 24,
                isBitPerfect: true
            ),
            currentTrack: track,
            queueVersion: 7,
            currentQueueIndex: 0,
            totalQueueCount: 1,
            queueWindowStart: 0,
            queueWindow: [track],
            rotorState: rotor
        )

        let payloads: [FlowSyncPayload] = [
            .pairRequest(PairRequestPayload(deviceId: "and-1", deviceName: "Pixel 9", uidHash: "abcdef123456", macAddress: "11:22:33:44:55:66", pin: "654321")),
            .pairConfirm(PairConfirmPayload(accepted: true, serverDeviceId: "mac-1", serverName: "MacBook Pro", serverMacAddress: "AA:BB:CC:DD:EE:FF", sharedSecret: "secret==", reason: nil)),
            .authChallenge(AuthChallengePayload(nonce: "nonce==", serverDeviceId: "mac-1", protocolVersion: 1)),
            .authResponse(AuthResponsePayload(deviceId: "and-1", deviceName: "Pixel 9", uidHash: "abcdef123456", macAddress: nil, hmac: "hmac==")),
            .authOk(AuthOkPayload(stateSnapshot: snapshot, capabilities: FlowSyncCapabilities())),
            .stateSync(snapshot),
            .command(.playTrackContext(tracks: [track], startIndex: 0, sourceTitle: "Избранное")),
            .handoffPrepare(HandoffPreparePayload(targetOwnerId: "mac-1", snapshot: snapshot, transferHeadphones: true, headphoneMode: .singlePointAuto, headphoneMac: "AA:BB:CC:DD:EE:FF", headphoneName: "WH-1000XM5", timeoutMs: 7000)),
            .handoffReady(HandoffReadyPayload(ready: true, preparedTrackId: "12345678", preparedPositionMs: 45000, canToggleBluetoothPower: true)),
            .handoffCommit(HandoffCommitPayload(newOwnerId: "mac-1", exactPositionMs: 45200, wasPlaying: true, snapshot: nil)),
            .handoffAbort(HandoffAbortPayload(reason: .headphonesConnectTimeout, restoreOwnerId: "and-1", message: "BT timeout")),
            .savedWavesSync(SavedWavesSyncPayload(presets: [], deletedPresets: [SavedWaveTombstoneDTO(id: "t1", deletedAtMs: 1732740000000)])),
            .audioPoolSync(AudioPoolSyncPayload(devices: [SharedAudioDeviceDTO(id: "bt:AA:BB:CC:DD:EE:FF", name: "WF-C500", transport: .bluetooth, hostPlatform: "both", bluetoothMac: "AA:BB:CC:DD:EE:FF", isConnectedOnMac: true, isSelected: true)], selectedHeadphoneMac: "AA:BB:CC:DD:EE:FF", selectedHeadphoneName: "WF-C500")),
            .ping(PingPayload(clientTimeMs: 1732740000000)),
            .pong(PongPayload(clientTimeMs: 1732740000000, serverTimeMs: 1732740000010)),
            .ack(AckPayload(status: "ok", action: "seek")),
            .error(ErrorPayload(code: "INVALID_COMMAND", message: "Bad payload", recoverable: true))
        ]

        let encoder = JSONEncoder()
        let decoder = JSONDecoder()

        for payload in payloads {
            let envelope = FlowSyncEnvelope(
                msgId: "msg-\(payload.messageType.rawValue)",
                replyTo: nil,
                senderId: "mac-1",
                stateRevision: 42,
                sentAtMs: 1732740000000,
                payload: payload
            )
            let data = try encoder.encode(envelope)
            let decoded = try decoder.decode(FlowSyncEnvelope.self, from: data)
            #expect(decoded == envelope)
            #expect(decoded.type == payload.messageType)
        }

        // Verify exact contract JSON keys on state_sync
        let stateData = try encoder.encode(FlowSyncEnvelope(senderId: "mac-1", stateRevision: 42, payload: .stateSync(snapshot)))
        let jsonObject = try JSONSerialization.jsonObject(with: stateData) as? [String: Any]
        #expect(jsonObject?["v"] as? Int == 1)
        #expect(jsonObject?["type"] as? String == "state_sync")
        #expect(jsonObject?["stateRevision"] as? Int == 42)
        let payloadDict = jsonObject?["payload"] as? [String: Any]
        #expect(payloadDict?["activeOwnerId"] as? String == "mac-1")
        #expect(payloadDict?["playbackRate"] as? Double == 1.0)
        #expect(payloadDict?["isShuffled"] as? Bool == true)
        #expect(payloadDict?["isVolumeFixed"] as? Bool == false)
        #expect(payloadDict?["queueVersion"] as? Int == 7)
        #expect((payloadDict?["rotorState"] as? [String: Any])?["vibe"] as? String == "energetic")
    }

    @Test("All CommandPayload actions serialize with expected action raw values")
    func testCommandPayloadActions() throws {
        let commands: [(CommandPayload, String)] = [
            (.play(), "play"),
            (.pause(), "pause"),
            (.togglePlayPause(), "togglePlayPause"),
            (.next(), "next"),
            (.previous(), "previous"),
            (.seek(positionMs: 12000), "seek"),
            (.setVolume(0.5), "setVolume"),
            (.adjustVolume(delta: -0.1), "adjustVolume"),
            (.setRepeat(.one), "setRepeat"),
            (.toggleShuffle(), "toggleShuffle"),
            (.playQueueIndex(3), "playQueueIndex"),
            (.playTrackContext(tracks: [], startIndex: 0, sourceTitle: "Album"), "playTrackContext"),
            (.startWave(context: WaveContextDTO(title: "W", subtitle: "S", seeds: ["user:onyourwave"]), vibe: "calm"), "startWave"),
            (.changeWaveVibe("sad"), "changeWaveVibe"),
            (.waveTuning(.moreLikeThis), "waveTuning"),
            (.toggleLike(trackId: "123", albumId: "456"), "toggleLike")
        ]

        let encoder = JSONEncoder()
        let decoder = JSONDecoder()

        for (cmd, expectedAction) in commands {
            let data = try encoder.encode(cmd)
            let dict = try JSONSerialization.jsonObject(with: data) as? [String: Any]
            #expect(dict?["action"] as? String == expectedAction)
            let decoded = try decoder.decode(CommandPayload.self, from: data)
            #expect(decoded == cmd)
        }
    }

    // MARK: - Track Conversion, Queue Windowing & Revision Guard

    @Test("YMTrack converts to SyncTrackDTO and back preserving metadata")
    func testTrackDTOConversion() {
        let ymTrack = YMTrack(
            id: "1001",
            title: "Starlight",
            version: "Live",
            durationMs: 240000,
            artists: [YMArtist(id: "55", name: "Muse")],
            albums: [YMAlbum(id: "77", title: "Black Holes", coverUri: "avatars.yandex.net/1/%%")],
            coverUri: nil,
            lyricsAvailable: true
        )

        let dto = SyncTrackDTO(from: ymTrack, isLiked: true)
        #expect(dto.id == "1001")
        #expect(dto.albumId == "77")
        #expect(dto.artistNames == ["Muse"])
        #expect(dto.artistIds == ["55"])
        #expect(dto.coverUri == "avatars.yandex.net/1/%%")
        #expect(dto.durationMs == 240000)
        #expect(dto.hasLyrics == true)
        #expect(dto.isLiked == true)

        let restored = dto.toYMTrack()
        #expect(restored.id == "1001")
        #expect(restored.primaryAlbumId == "77")
        #expect(restored.artists.first?.name == "Muse")
        #expect(restored.artists.first?.id == "55")
        #expect(restored.durationMs == 240000)
        #expect(restored.hasLyrics == true)
    }

    @Test("RotorSyncDTO caps excludedTrackIds at 30 and recentSeenTrackIds at 100")
    func testRotorSyncLimits() {
        let excluded = (1...50).map(String.init)
        let seen = (1...150).map(String.init)
        let dto = RotorSyncDTO(
            isWaveActive: true,
            context: WaveContextDTO(title: "Моя волна", subtitle: "", seeds: ["user:onyourwave"]),
            excludedTrackIds: excluded,
            recentSeenTrackIds: seen
        )

        #expect(dto.excludedTrackIds.count == 30)
        #expect(dto.excludedTrackIds.first == "21")
        #expect(dto.recentSeenTrackIds.count == 100)
        #expect(dto.recentSeenTrackIds.first == "51")
    }

    @Test("Queue windowing slices max [index-5 ... index+25] and omits when unchanged")
    func testQueueWindowing() {
        let tracks = (0..<3000).map { i in
            YMTrack(id: "\(i)", title: "Track \(i)", durationMs: 180000)
        }

        let midSlice = FlowSyncQueueWindow.slice(queue: tracks, currentIndex: 100, includeWindow: true, likedTrackIds: ["100"])
        #expect(midSlice.currentQueueIndex == 100)
        #expect(midSlice.totalQueueCount == 3000)
        #expect(midSlice.queueWindowStart == 95)
        #expect(midSlice.queueWindow?.count == 31)
        #expect(midSlice.queueWindow?.first?.id == "95")
        #expect(midSlice.queueWindow?.last?.id == "125")
        #expect(midSlice.queueWindow?.first(where: { $0.id == "100" })?.isLiked == true)

        let headSlice = FlowSyncQueueWindow.slice(queue: tracks, currentIndex: 2, includeWindow: true)
        #expect(headSlice.queueWindowStart == 0)
        #expect(headSlice.queueWindow?.count == 28)

        let tailSlice = FlowSyncQueueWindow.slice(queue: tracks, currentIndex: 2998, includeWindow: true)
        #expect(tailSlice.queueWindowStart == 2993)
        #expect(tailSlice.queueWindow?.count == 7)

        let unchangedSlice = FlowSyncQueueWindow.slice(queue: tracks, currentIndex: 101, includeWindow: false)
        #expect(unchangedSlice.queueWindow == nil)
        #expect(unchangedSlice.totalQueueCount == 3000)
    }

    @Test("FlowSyncRevisionGuard rejects stale state_sync revisions")
    func testRevisionGuard() {
        var guardState = FlowSyncRevisionGuard()
        #expect(guardState.shouldAccept(stateRevision: 1) == true)
        #expect(guardState.shouldAccept(stateRevision: 5) == true)
        #expect(guardState.shouldAccept(stateRevision: 4) == false)
        #expect(guardState.shouldAccept(stateRevision: 0) == false)
        #expect(guardState.shouldAccept(stateRevision: 5) == true)
        #expect(guardState.shouldAccept(stateRevision: 6) == true)
        #expect(guardState.lastAppliedRevision == 6)
    }

    // MARK: - Security, PIN TTL, Keychain & HMAC

    @Test("uidHash matches first 12 lowercase hex chars of SHA-256")
    func testUidHashComputation() {
        let uid = "123456789"
        let digest = SHA256.hash(data: Data(uid.utf8)).map { String(format: "%02x", $0) }.joined()
        let expected = String(digest.prefix(12))

        #expect(FlowSyncSecurity.computeUidHash(ownerUid: uid) == expected)
        #expect(FlowSyncSecurity.computeUidHash(ownerUid: "  123456789 \n") == expected)
        #expect(FlowSyncSecurity.computeUidHash(ownerUid: "") == "")
        #expect(expected.count == 12)
    }

    @Test("Pairing PIN enforces 120s TTL, account uidHash match, and Keychain persistence")
    func testPairingAndKeychainPersistence() async throws {
        let keychain = makeIsolatedKeychain()
        defer { try? keychain.clearAll() }

        let security = FlowSyncSecurity(keychain: keychain)
        let uidHash = FlowSyncSecurity.computeUidHash(ownerUid: "998877")
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)

        let session = await security.startPairingWindow(ttlSeconds: 120, now: t0)
        #expect(session.pin.count == 6)
        let pinIsNumeric = session.pin.allSatisfy { $0.isNumber }
        #expect(pinIsNumeric)

        // Expired PIN at t0 + 121s -> rejected 4001
        let expiredResult = await security.processPairingRequest(
            PairRequestPayload(deviceId: "android-1", deviceName: "Pixel", uidHash: uidHash, pin: session.pin),
            expectedUidHash: uidHash,
            serverName: "Mac",
            serverMacAddress: "AA:BB:CC:DD:EE:FF",
            now: t0.addingTimeInterval(121)
        )
        if case .rejected(let confirm, let code) = expiredResult {
            #expect(confirm.accepted == false)
            #expect(code == FlowSyncConstants.closeCodeUnauthorized)
        } else {
            Issue.record("Expected expired PIN to be rejected")
        }

        // Start fresh window and test account mismatch -> 4002
        let session2 = await security.startPairingWindow(ttlSeconds: 120, now: t0)
        let mismatchResult = await security.processPairingRequest(
            PairRequestPayload(deviceId: "android-1", deviceName: "Pixel", uidHash: "deadbeef0000", pin: session2.pin),
            expectedUidHash: uidHash,
            serverName: "Mac",
            serverMacAddress: nil,
            now: t0.addingTimeInterval(10)
        )
        if case .rejected(let confirm, let code) = mismatchResult {
            #expect(confirm.reason == "ACCOUNT_MISMATCH")
            #expect(code == FlowSyncConstants.closeCodeAccountMismatch)
        } else {
            Issue.record("Expected account mismatch to reject with 4002")
        }

        // Valid pairing
        let successResult = await security.processPairingRequest(
            PairRequestPayload(deviceId: "android-1", deviceName: "Pixel 9", uidHash: uidHash, macAddress: "11:22:33:44:55:66", pin: session2.pin),
            expectedUidHash: uidHash,
            serverName: "MacBook Pro",
            serverMacAddress: "AA:BB:CC:DD:EE:FF",
            now: t0.addingTimeInterval(15)
        )

        guard case .accepted(let confirm, let peer) = successResult else {
            Issue.record("Expected valid pairing to succeed")
            return
        }
        #expect(confirm.accepted == true)
        #expect(confirm.sharedSecret == peer.sharedSecret)
        #expect(Data(base64Encoded: peer.sharedSecret)?.count == 32)
        #expect(await security.activePairingSession(now: t0.addingTimeInterval(20)) == nil)

        // Verify persisted in Keychain via a fresh FlowSyncSecurity instance
        let reloadedSecurity = FlowSyncSecurity(keychain: keychain)
        let loadedPeer = await reloadedSecurity.peer(for: "android-1")
        #expect(loadedPeer == peer)
    }

    @Test("HMAC-SHA256 challenge-response rejects wrong secret, wrong nonce, and uidHash mismatch")
    func testChallengeResponseHMAC() async throws {
        let keychain = makeIsolatedKeychain()
        defer { try? keychain.clearAll() }

        let security = FlowSyncSecurity(keychain: keychain)
        let uidHash = FlowSyncSecurity.computeUidHash(ownerUid: "424242")
        let secret = FlowSyncSecurity.generateSharedSecret()
        let peer = PairedPeerRecord(peerDeviceId: "android-1", peerName: "Galaxy", sharedSecret: secret)
        try await security.savePeer(peer)

        let nonce = FlowSyncSecurity.generateNonce()
        let hmac = try #require(FlowSyncSecurity.computeAuthHMAC(
            sharedSecretBase64: secret,
            nonce: nonce,
            deviceId: "android-1",
            uidHash: uidHash
        ))

        let valid = await security.verifyAuthResponse(
            AuthResponsePayload(deviceId: "android-1", deviceName: "Galaxy", uidHash: uidHash, hmac: hmac),
            nonce: nonce,
            expectedUidHash: uidHash
        )
        #expect(valid == .authenticated(peer: peer))

        let badHmac = await security.verifyAuthResponse(
            AuthResponsePayload(deviceId: "android-1", deviceName: "Galaxy", uidHash: uidHash, hmac: Data(repeating: 0, count: 32).base64EncodedString()),
            nonce: nonce,
            expectedUidHash: uidHash
        )
        #expect(badHmac == .rejected(closeCode: FlowSyncConstants.closeCodeUnauthorized, reason: "INVALID_HMAC"))

        let wrongNonce = await security.verifyAuthResponse(
            AuthResponsePayload(deviceId: "android-1", deviceName: "Galaxy", uidHash: uidHash, hmac: hmac),
            nonce: FlowSyncSecurity.generateNonce(),
            expectedUidHash: uidHash
        )
        #expect(wrongNonce == .rejected(closeCode: FlowSyncConstants.closeCodeUnauthorized, reason: "INVALID_HMAC"))

        let wrongUid = await security.verifyAuthResponse(
            AuthResponsePayload(deviceId: "android-1", deviceName: "Galaxy", uidHash: "000000000000", hmac: hmac),
            nonce: nonce,
            expectedUidHash: uidHash
        )
        #expect(wrongUid == .rejected(closeCode: FlowSyncConstants.closeCodeAccountMismatch, reason: "ACCOUNT_MISMATCH"))
    }

    @Test("Bonjour TXT record entries conform to FlowSync v1 spec")
    func testBonjourTXTEntries() {
        let entries = FlowSyncServer.buildTXTEntries(
            deviceId: "mac-uuid",
            displayName: "MacBook Pro",
            uidHash: "a1b2c3d4e5f6",
            macAddress: "AA:BB:CC:DD:EE:FF"
        )
        #expect(entries == [
            "v": "1",
            "id": "mac-uuid",
            "name": "MacBook Pro",
            "platform": "macos",
            "uidHash": "a1b2c3d4e5f6",
            "mac": "AA:BB:CC:DD:EE:FF"
        ])
    }

    // MARK: - Live Loopback WebSocket Handshake Test

    @Test("FlowSyncServer listener does not keep peer-to-peer Wi-Fi (AWDL) on, which Android clients cannot use")
    func testListenerDoesNotIncludePeerToPeer() {
        #expect(FlowSyncServer.makeListenerParameters().includePeerToPeer == false)
    }

    @Test("FlowSyncServer WebSocket loopback handles pairing, HMAC auth, ping/pong, and 4001/4002 close codes")
    func testFlowSyncServerWebSocketLoopback() async throws {
        let keychain = makeIsolatedKeychain()
        defer { try? keychain.clearAll() }

        let ownerUid = "777888999"
        let uidHash = FlowSyncSecurity.computeUidHash(ownerUid: ownerUid)
        let security = FlowSyncSecurity(keychain: keychain)
        let macDeviceId = await security.localDeviceId()

        let expectedSnapshot = PlaybackStateSnapshot(
            activeOwnerId: macDeviceId,
            isPlaying: true,
            positionMs: 15000,
            durationMs: 180000,
            playbackRate: 1.0,
            volume: 0.7,
            currentTrack: SyncTrackDTO(id: "555", title: "Loopback Track", durationMs: 180000)
        )

        let server = FlowSyncServer(
            security: security,
            displayName: "TestMac",
            ownerUid: ownerUid,
            macAddress: "AA:BB:CC:DD:EE:FF",
            port: 0,
            advertiseBonjour: false,
            pingIntervalSeconds: 0,
            authTimeoutSeconds: 5,
            snapshotProvider: { expectedSnapshot }
        )

        try await server.start()
        defer {
            Task { await server.stop() }
        }

        // Wait up to 3s for listener port
        var port: UInt16?
        for _ in 0..<30 {
            if let p = await server.listeningPort, p > 0 {
                port = p
                break
            }
            try await Task.sleep(for: .milliseconds(100))
        }
        let resolvedPort = try #require(port)
        let url = try #require(URL(string: "ws://127.0.0.1:\(resolvedPort)"))
        let encoder = JSONEncoder()
        let decoder = JSONDecoder()

        // 1. Pair over WebSocket
        let pairingSession = await security.startPairingWindow()
        let pairTask = URLSession.shared.webSocketTask(with: url)
        pairTask.resume()

        let challengeMsg = try await receiveEnvelope(from: pairTask, decoder: decoder)
        guard case .authChallenge(let challenge) = challengeMsg.payload else {
            Issue.record("Expected auth_challenge on connect")
            return
        }
        #expect(challenge.serverDeviceId == macDeviceId)

        let pairReq = FlowSyncEnvelope(
            senderId: "android-test-1",
            payload: .pairRequest(PairRequestPayload(
                deviceId: "android-test-1",
                deviceName: "Pixel Test",
                uidHash: uidHash,
                macAddress: "11:22:33:44:55:66",
                pin: pairingSession.pin
            ))
        )
        try await sendEnvelope(pairReq, over: pairTask, encoder: encoder)

        let confirmMsg = try await receiveEnvelope(from: pairTask, decoder: decoder)
        guard case .pairConfirm(let confirm) = confirmMsg.payload else {
            Issue.record("Expected pair_confirm")
            return
        }
        #expect(confirm.accepted == true)
        let sharedSecret = try #require(confirm.sharedSecret)

        let authOkMsg = try await receiveEnvelope(from: pairTask, decoder: decoder)
        guard case .authOk(let authOk) = authOkMsg.payload else {
            Issue.record("Expected auth_ok after pairing")
            return
        }
        #expect(authOk.stateSnapshot == expectedSnapshot)
        pairTask.cancel(with: .normalClosure, reason: nil)

        // 2. Reconnect with HMAC challenge-response + Ping/Pong
        let authTask = URLSession.shared.webSocketTask(with: url)
        authTask.resume()

        let reconnectChallengeMsg = try await receiveEnvelope(from: authTask, decoder: decoder)
        guard case .authChallenge(let reconnectChallenge) = reconnectChallengeMsg.payload else {
            Issue.record("Expected auth_challenge on reconnect")
            return
        }

        let hmac = try #require(FlowSyncSecurity.computeAuthHMAC(
            sharedSecretBase64: sharedSecret,
            nonce: reconnectChallenge.nonce,
            deviceId: "android-test-1",
            uidHash: uidHash
        ))
        let authResp = FlowSyncEnvelope(
            senderId: "android-test-1",
            payload: .authResponse(AuthResponsePayload(
                deviceId: "android-test-1",
                deviceName: "Pixel Test",
                uidHash: uidHash,
                hmac: hmac
            ))
        )
        try await sendEnvelope(authResp, over: authTask, encoder: encoder)

        let reconnectOk = try await receiveEnvelope(from: authTask, decoder: decoder)
        guard case .authOk = reconnectOk.payload else {
            Issue.record("Expected auth_ok on valid HMAC reconnect")
            return
        }

        let pingEnv = FlowSyncEnvelope(
            senderId: "android-test-1",
            payload: .ping(PingPayload(clientTimeMs: 123456))
        )
        try await sendEnvelope(pingEnv, over: authTask, encoder: encoder)
        let pongEnv = try await receiveEnvelope(from: authTask, decoder: decoder)
        guard case .pong(let pong) = pongEnv.payload else {
            Issue.record("Expected pong reply")
            return
        }
        #expect(pong.clientTimeMs == 123456)
        #expect(pongEnv.replyTo == pingEnv.msgId)
        authTask.cancel(with: .normalClosure, reason: nil)

        // 3. Account mismatch closes with 4002
        let mismatchTask = URLSession.shared.webSocketTask(with: url)
        mismatchTask.resume()
        _ = try await receiveEnvelope(from: mismatchTask, decoder: decoder)
        let mismatchResp = FlowSyncEnvelope(
            senderId: "android-test-1",
            payload: .authResponse(AuthResponsePayload(
                deviceId: "android-test-1",
                deviceName: "Pixel Test",
                uidHash: "000000000000",
                hmac: hmac
            ))
        )
        try await sendEnvelope(mismatchResp, over: mismatchTask, encoder: encoder)
        let closeCodeMismatch = try await waitForCloseCode(on: mismatchTask)
        #expect(closeCodeMismatch == Int(FlowSyncConstants.closeCodeAccountMismatch))

        // 4. Invalid HMAC closes with 4001
        let badAuthTask = URLSession.shared.webSocketTask(with: url)
        badAuthTask.resume()
        _ = try await receiveEnvelope(from: badAuthTask, decoder: decoder)
        let badAuthResp = FlowSyncEnvelope(
            senderId: "android-test-1",
            payload: .authResponse(AuthResponsePayload(
                deviceId: "android-test-1",
                deviceName: "Pixel Test",
                uidHash: uidHash,
                hmac: Data(repeating: 1, count: 32).base64EncodedString()
            ))
        )
        try await sendEnvelope(badAuthResp, over: badAuthTask, encoder: encoder)
        let closeCodeBadAuth = try await waitForCloseCode(on: badAuthTask)
        #expect(closeCodeBadAuth == Int(FlowSyncConstants.closeCodeUnauthorized))
    }

    private func sendEnvelope(_ envelope: FlowSyncEnvelope, over task: URLSessionWebSocketTask, encoder: JSONEncoder) async throws {
        let data = try encoder.encode(envelope)
        let text = String(decoding: data, as: UTF8.self)
        try await task.send(.string(text))
    }

    private func receiveEnvelope(from task: URLSessionWebSocketTask, decoder: JSONDecoder) async throws -> FlowSyncEnvelope {
        let message = try await task.receive()
        switch message {
        case .string(let text):
            return try decoder.decode(FlowSyncEnvelope.self, from: Data(text.utf8))
        case .data(let data):
            return try decoder.decode(FlowSyncEnvelope.self, from: data)
        @unknown default:
            throw FlowSyncTransportError.encodingFailed
        }
    }

    private func waitForCloseCode(on task: URLSessionWebSocketTask) async throws -> Int {
        do {
            _ = try await task.receive()
        } catch {
            // Expected error when server closes socket
        }
        return task.closeCode.rawValue
    }
}

// MARK: - Phase 2 Mocks & Test Helpers

private final class MockBluetoothBackend: BluetoothSystemBackend, @unchecked Sendable {
    private let lock = NSLock()
    var canTogglePower: Bool
    private var powerOn: Bool
    private var devices: [BluetoothDeviceSnapshot]
    private var openAttemptsRemainingToFail: Int
    private var closedAddresses: [String] = []
    private var openAddresses: [String] = []
    private var powerHistory: [Bool] = []

    init(
        canTogglePower: Bool = true,
        powerOn: Bool = false,
        devices: [BluetoothDeviceSnapshot] = [],
        failOpenCount: Int = 0
    ) {
        self.canTogglePower = canTogglePower
        self.powerOn = powerOn
        self.devices = devices
        self.openAttemptsRemainingToFail = failOpenCount
    }

    func isPowerOn() -> Bool {
        lock.withLock { powerOn }
    }

    func setPower(enabled: Bool) -> Bool {
        lock.withLock {
            guard canTogglePower else { return false }
            powerOn = enabled
            powerHistory.append(enabled)
            return true
        }
    }

    func pairedDevices() -> [BluetoothDeviceSnapshot] {
        lock.withLock { devices }
    }

    func openConnection(address: String) async -> Bool {
        let normalized = MacBluetoothHandoffController.normalizeMacAddress(address)
        return lock.withLock {
            openAddresses.append(normalized)
            if openAttemptsRemainingToFail > 0 {
                openAttemptsRemainingToFail -= 1
                return false
            }
            if let idx = devices.firstIndex(where: { $0.address == normalized }) {
                let d = devices[idx]
                devices[idx] = BluetoothDeviceSnapshot(
                    address: d.address,
                    name: d.name,
                    isConnected: true,
                    deviceClassMajor: d.deviceClassMajor,
                    deviceClassMinor: d.deviceClassMinor,
                    serviceClassMajor: d.serviceClassMajor
                )
            }
            return true
        }
    }

    func closeConnection(address: String) async -> Bool {
        let normalized = MacBluetoothHandoffController.normalizeMacAddress(address)
        return lock.withLock {
            if let idx = devices.firstIndex(where: { $0.address == normalized }) {
                let d = devices[idx]
                guard !d.isHIDDevice else { return false }
                closedAddresses.append(normalized)
                devices[idx] = BluetoothDeviceSnapshot(
                    address: d.address,
                    name: d.name,
                    isConnected: false,
                    deviceClassMajor: d.deviceClassMajor,
                    deviceClassMinor: d.deviceClassMinor,
                    serviceClassMajor: d.serviceClassMajor
                )
                return true
            }
            closedAddresses.append(normalized)
            return true
        }
    }

    func recordedClosedAddresses() -> [String] { lock.withLock { closedAddresses } }
    func recordedOpenAddresses() -> [String] { lock.withLock { openAddresses } }
}

private actor MockFlowSyncTransport: FlowSyncTransport {
    nonisolated let events: AsyncStream<FlowSyncTransportEvent>
    private nonisolated let continuation: AsyncStream<FlowSyncTransportEvent>.Continuation
    private(set) var sentEnvelopes: [(peerId: String?, envelope: FlowSyncEnvelope)] = []
    private(set) var isRunning = false

    init() {
        let (stream, cont) = AsyncStream.makeStream(of: FlowSyncTransportEvent.self)
        self.events = stream
        self.continuation = cont
    }

    func start() async throws {
        isRunning = true
        continuation.yield(.stateChanged(.listening(port: 9999)))
    }

    func stop() async {
        isRunning = false
        continuation.yield(.stateChanged(.stopped))
    }

    func send(_ envelope: FlowSyncEnvelope, to peerId: String?) async throws {
        sentEnvelopes.append((peerId: peerId, envelope: envelope))
    }

    func disconnectPeer(_ peerId: String, code: UInt16, reason: String?) async {
        continuation.yield(.peerDisconnected(peerId: peerId, reason: reason))
    }

    func emit(_ event: FlowSyncTransportEvent) {
        continuation.yield(event)
    }

    func lastSent(ofType type: FlowSyncMessageType) -> FlowSyncEnvelope? {
        sentEnvelopes.last(where: { $0.envelope.type == type })?.envelope
    }
}

private final class MutableClock: @unchecked Sendable {
    private let lock = NSLock()
    var uptime: TimeInterval = 1000.0
    var epochMs: Int64 = 1_732_740_000_000

    func getUptime() -> TimeInterval { lock.withLock { uptime } }
    func advance(seconds: TimeInterval) { lock.withLock { uptime += seconds } }
    func getEpochMs() -> Int64 { lock.withLock { epochMs } }
}

@Suite("FlowSync v1 Phase 2 — Bluetooth HID Protection & Handoff Coordinator", .serialized)
struct FlowSyncPhase2Tests {

    private static let testHeadphones = BluetoothDeviceSnapshot(
        address: "AA:BB:CC:DD:EE:01",
        name: "Sony WH-1000XM5",
        isConnected: false,
        deviceClassMajor: UInt32(kBluetoothDeviceClassMajorAudio)
    )

    private static let testHIDMouse = BluetoothDeviceSnapshot(
        address: "AA:BB:CC:DD:EE:02",
        name: "Magic Mouse",
        isConnected: true,
        deviceClassMajor: UInt32(kBluetoothDeviceClassMajorPeripheral)
    )

    private static let testHIDKeyboard = BluetoothDeviceSnapshot(
        address: "AA:BB:CC:DD:EE:03",
        name: "Magic Keyboard",
        isConnected: true,
        deviceClassMajor: UInt32(kBluetoothDeviceClassMajorPeripheral)
    )

    private func makeFastBTTiming() -> BluetoothHandoffTiming {
        BluetoothHandoffTiming(
            powerReadyTimeoutMs: 500,
            powerPollIntervalMs: 10,
            connectTimeoutMs: 1500,
            retryDelayMs: 30,
            routingStabilizationMs: 10,
            disconnectTimeoutMs: 250,
            rfGuardCooldownMs: 20,
            audioRouteWaitTimeoutMs: 50,
            idlePowerOffDelayMs: 5000
        )
    }

    private func makeMockStreamResolver(shouldFail: Bool = false) -> AudioPlayerEngine.StreamResolver {
        return { trackId, _, _, _ in
            if shouldFail {
                throw YMAPIError.decodingError("Mock stream resolution failure")
            }
            let testURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("flowsync_mock_\(trackId).wav")
            if !FileManager.default.fileExists(atPath: testURL.path) {
                var wav = Data("RIFF".utf8)
                wav.append(contentsOf: [36 + 16, 0, 0, 0]) // ChunkSize
                wav.append(contentsOf: "WAVE".utf8)
                wav.append(contentsOf: "fmt ".utf8)
                wav.append(contentsOf: [16, 0, 0, 0, 1, 0, 1, 0]) // PCM, mono
                wav.append(contentsOf: [0x44, 0xAC, 0, 0, 0x88, 0x58, 1, 0]) // 44100 Hz
                wav.append(contentsOf: [2, 0, 16, 0]) // 16-bit
                wav.append(contentsOf: "data".utf8)
                wav.append(contentsOf: [16, 0, 0, 0])
                wav.append(Data(count: 16))
                try? wav.write(to: testURL)
            }
            let info = YMDownloadInfo(
                codec: "mp3",
                bitrateInKbps: 320,
                gain: false,
                preview: false,
                downloadInfoUrl: testURL,
                direct: true
            )
            return YMNetworkClient.YMResolvedAudioStream(
                url: testURL,
                downloadInfo: info,
                allAvailableInfos: [info]
            )
        }
    }

    @MainActor
    private func makeHarness(
        btBackend: MockBluetoothBackend = MockBluetoothBackend(powerOn: true),
        streamShouldFail: Bool = false,
        config: FlowSyncCoordinatorConfig = FlowSyncCoordinatorConfig(
            heartbeatIntervalSeconds: 60,
            interpolationIntervalMs: 50,
            seekThrottleSeconds: 0.150,
            seekLockDurationSeconds: 0.700,
            volumeThrottleSeconds: 0.100,
            shortDisconnectGraceSeconds: 0.15,
            handoffTimeoutMs: 1500,
            inactivityMinuteScaleSeconds: 0.05
        ),
        clock: MutableClock = MutableClock()
    ) async -> (
        coordinator: FlowSyncCoordinator,
        transport: MockFlowSyncTransport,
        btController: MacBluetoothHandoffController,
        audioEngine: AudioPlayerEngine,
        rotorService: RotorService,
        keychain: KeychainManager,
        defaultsSuite: String
    ) {
        let suite = "com.yandexmusic.mac.tests.flowsync.phase2.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        let keychain = KeychainManager(service: suite)
        let security = FlowSyncSecurity(keychain: keychain)
        let transport = MockFlowSyncTransport()
        let btController = MacBluetoothHandoffController(
            backend: btBackend,
            timing: makeFastBTTiming(),
            audioRouteReadyCheck: { _ in true },
            audioRouteAbsentCheck: { _ in true }
        )
        let audioEngine = AudioPlayerEngine(streamResolver: makeMockStreamResolver(shouldFail: streamShouldFail))
        let rotorService = RotorService()
        let tempWavesURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("flowsync_waves_\(UUID().uuidString).json")
        let savedWaveStore = SavedWavePresetStore(storageURL: tempWavesURL)

        let coordinator = FlowSyncCoordinator(
            transport: transport,
            security: security,
            bluetoothController: btController,
            audioEngine: audioEngine,
            rotorService: rotorService,
            savedWaveStore: savedWaveStore,
            defaults: defaults,
            config: config,
            uptimeProvider: { clock.getUptime() },
            epochMsProvider: { clock.getEpochMs() }
        )
        await coordinator.start()
        return (coordinator, transport, btController, audioEngine, rotorService, keychain, suite)
    }

    @MainActor
    private func cleanupHarness(keychain: KeychainManager, suite: String, coordinator: FlowSyncCoordinator, audioEngine: AudioPlayerEngine? = nil) async {
        audioEngine?.cleanup()
        await coordinator.stop()
        try? keychain.clearAll()
        UserDefaults.standard.removePersistentDomain(forName: suite)
    }

    // MARK: - 1. Dynamic IOBluetooth & 3 HID Protection Rules

    @Test("Dynamic IOBluetooth loader returns canTogglePower = false without crashing when symbols are missing")
    func testDynamicIOBluetoothMissingSymbolsGracefulFallback() {
        let missingBackend = LiveIOBluetoothBackend(frameworkPath: "/nonexistent/path/IOBluetooth.framework/IOBluetooth")
        #expect(missingBackend.canTogglePower == false)
        #expect(missingBackend.isPowerOn() == false)
        #expect(missingBackend.setPower(enabled: true) == false)
    }

    @Test("HID Protection Rule 1: BT stays ON when autoManageBluetooth == false")
    func testHIDRule1AutoManageDisabledKeepsBTOn() async {
        let backend = MockBluetoothBackend(powerOn: false, devices: [Self.testHeadphones])
        let controller = MacBluetoothHandoffController(backend: backend, timing: makeFastBTTiming())

        await controller.resetFlowEnabledFlagForTesting(true)
        _ = backend.setPower(enabled: true)
        #expect(backend.isPowerOn() == true)

        let turnedOff = await controller.disableBluetoothIfSafe(
            autoManageBluetooth: false,
            excludingAudioAddress: Self.testHeadphones.address
        )
        #expect(turnedOff == false)
        #expect(backend.isPowerOn() == true)
    }

    @Test("HID Protection Rule 2: BT stays ON when didFlowEnableBluetooth == false")
    func testHIDRule2UserEnabledBTKeepsBTOn() async {
        let connectedHeadphones = BluetoothDeviceSnapshot(
            address: Self.testHeadphones.address,
            name: Self.testHeadphones.name,
            isConnected: true,
            deviceClassMajor: UInt32(kBluetoothDeviceClassMajorAudio)
        )
        let backend = MockBluetoothBackend(powerOn: true, devices: [connectedHeadphones])
        let controller = MacBluetoothHandoffController(
            backend: backend,
            timing: makeFastBTTiming(),
            audioRouteReadyCheck: { _ in true },
            audioRouteAbsentCheck: { _ in true }
        )

        let res = await controller.prepareHeadphonesForIncomingHandoff(
            macAddress: connectedHeadphones.address,
            mode: .singlePointAuto,
            autoManageBluetooth: true
        )
        #expect(res == .connected)
        #expect(await controller.didFlowEnableBluetooth == false)

        let releaseRes = await controller.releaseHeadphonesCleanly(
            macAddress: connectedHeadphones.address,
            mode: .singlePointAuto,
            autoManageBluetooth: true
        )
        #expect(releaseRes.aclDisconnected == true)
        #expect(releaseRes.powerTurnedOff == false)
        #expect(backend.isPowerOn() == true)
        #expect(backend.recordedClosedAddresses() == [connectedHeadphones.address])
    }

    @Test("HID Protection Rule 3: BT stays ON when paired mouse/keyboard/trackpad is connected, and turns OFF only when all 3 rules pass")
    func testHIDRule3ConnectedHIDBlocksPowerOffAndAllowsWhenClear() async {
        // Case A: Connected Magic Mouse + Magic Keyboard block BT power off
        let backendWithHID = MockBluetoothBackend(
            powerOn: false,
            devices: [Self.testHeadphones, Self.testHIDMouse, Self.testHIDKeyboard]
        )
        let controllerWithHID = MacBluetoothHandoffController(
            backend: backendWithHID,
            timing: makeFastBTTiming(),
            audioRouteReadyCheck: { _ in true },
            audioRouteAbsentCheck: { _ in true }
        )

        let prepA = await controllerWithHID.prepareHeadphonesForIncomingHandoff(
            macAddress: Self.testHeadphones.address,
            mode: .singlePointAuto,
            autoManageBluetooth: true
        )
        #expect(prepA == .connected)
        #expect(await controllerWithHID.didFlowEnableBluetooth == true)
        #expect(backendWithHID.isPowerOn() == true)

        let turnedOffWithHID = await controllerWithHID.disableBluetoothIfSafe(
            autoManageBluetooth: true,
            excludingAudioAddress: Self.testHeadphones.address
        )
        #expect(turnedOffWithHID == false)
        #expect(backendWithHID.isPowerOn() == true)
        #expect(!backendWithHID.recordedClosedAddresses().contains(Self.testHIDMouse.address))
        #expect(!backendWithHID.recordedClosedAddresses().contains(Self.testHIDKeyboard.address))

        // Case B: No HID devices connected, autoManageBluetooth == true, didFlowEnableBluetooth == true -> disableBluetoothIfSafe turns BT OFF
        let backendClean = MockBluetoothBackend(powerOn: false, devices: [Self.testHeadphones])
        let controllerClean = MacBluetoothHandoffController(
            backend: backendClean,
            timing: makeFastBTTiming(),
            audioRouteReadyCheck: { _ in true },
            audioRouteAbsentCheck: { _ in true }
        )

        let prepB = await controllerClean.prepareHeadphonesForIncomingHandoff(
            macAddress: Self.testHeadphones.address,
            mode: .singlePointAuto,
            autoManageBluetooth: true
        )
        #expect(prepB == .connected)
        #expect(await controllerClean.didFlowEnableBluetooth == true)

        let releaseB = await controllerClean.releaseHeadphonesCleanly(
            macAddress: Self.testHeadphones.address,
            mode: .singlePointAuto,
            autoManageBluetooth: true
        )
        #expect(releaseB.aclDisconnected == true)
        #expect(releaseB.powerTurnedOff == false)
        // Power stays ON immediately after release (deferred idle timer handles power-off later)
        #expect(backendClean.isPowerOn() == true)

        let turnedOffClean = await controllerClean.disableBluetoothIfSafe(
            autoManageBluetooth: true,
            excludingAudioAddress: Self.testHeadphones.address
        )
        #expect(turnedOffClean == true)
        #expect(backendClean.isPowerOn() == false)
        #expect(await controllerClean.didFlowEnableBluetooth == false)
    }

    @Test("Bluetooth openConnection retries once after delay and schedules deferred BT rollback on failure")
    func testBluetoothRetryAndRollback() async {
        // 1 failure then success on retry
        let retryBackend = MockBluetoothBackend(powerOn: false, devices: [Self.testHeadphones], failOpenCount: 1)
        let retryController = MacBluetoothHandoffController(
            backend: retryBackend,
            timing: makeFastBTTiming(),
            audioRouteReadyCheck: { _ in true },
            audioRouteAbsentCheck: { _ in true }
        )
        let retryResult = await retryController.prepareHeadphonesForIncomingHandoff(
            macAddress: Self.testHeadphones.address,
            mode: .singlePointAuto,
            autoManageBluetooth: true
        )
        #expect(retryResult == .connected)
        #expect(retryBackend.recordedOpenAddresses().count == 2)

        // 2 failures -> fails with headphonesConnectTimeout and keeps BT ON immediately (deferred idle rollback)
        let failBackend = MockBluetoothBackend(powerOn: false, devices: [Self.testHeadphones], failOpenCount: 5)
        let failController = MacBluetoothHandoffController(
            backend: failBackend,
            timing: makeFastBTTiming(),
            audioRouteReadyCheck: { _ in true },
            audioRouteAbsentCheck: { _ in true }
        )
        let failResult = await failController.prepareHeadphonesForIncomingHandoff(
            macAddress: Self.testHeadphones.address,
            mode: .singlePointAuto,
            autoManageBluetooth: true
        )
        if case .failed(let reason, _) = failResult {
            #expect(reason == .headphonesConnectTimeout)
        } else {
            Issue.record("Expected headphonesConnectTimeout failure")
        }
        #expect(failBackend.isPowerOn() == true)
        #expect(await failController.didFlowEnableBluetooth == true)
        let turnedOff = await failController.disableBluetoothIfSafe(autoManageBluetooth: true)
        #expect(turnedOff == true)
        #expect(failBackend.isPowerOn() == false)
    }

    @Test("CoreAudio Hog Mode policy forbids exclusive mode on Bluetooth output")
    func testCoreAudioHogModeForbiddenOnBluetooth() {
        #expect(CoreAudioDeviceManager.canAcquireHogMode(for: .bluetooth) == false)
        #expect(CoreAudioDeviceManager.canAcquireHogMode(for: .usb) == true)
        #expect(CoreAudioDeviceManager.canAcquireHogMode(for: .builtIn) == true)
    }

    // MARK: - 2. Handoff State Machine, Single Active Owner & Sync Rules

    @Test("Android -> Mac handoff transaction (prepare -> ready -> commit) applies 150ms micro-fade and claims ownership")
    @MainActor
    func testIncomingHandoffSuccessStateMachine() async throws {
        let btBackend = MockBluetoothBackend(powerOn: false, devices: [Self.testHeadphones])
        let harness = await makeHarness(btBackend: btBackend)
        defer { harness.audioEngine.cleanup() }

        let peerId = "android-peer-1"
        await harness.transport.emit(.peerConnected(peerId: peerId, peerName: "Pixel 9", capabilities: nil))
        try await Task.sleep(for: .milliseconds(30))

        let track = SyncTrackDTO(id: "777", title: "Handoff Track", durationMs: 200_000)
        let snapshot = PlaybackStateSnapshot(
            activeOwnerId: peerId,
            isPlaying: true,
            positionMs: 30_000,
            durationMs: 200_000,
            playbackRate: 1.0,
            volume: 0.75,
            currentTrack: track,
            queueVersion: 2,
            currentQueueIndex: 0,
            totalQueueCount: 1,
            queueWindowStart: 0,
            queueWindow: [track]
        )

        let prepareEnv = FlowSyncEnvelope(
            senderId: peerId,
            stateRevision: 10,
            payload: .handoffPrepare(HandoffPreparePayload(
                targetOwnerId: harness.coordinator.localDeviceId,
                snapshot: snapshot,
                transferHeadphones: true,
                headphoneMode: .singlePointAuto,
                headphoneMac: Self.testHeadphones.address,
                headphoneName: Self.testHeadphones.name,
                timeoutMs: 2000
            ))
        )
        await harness.transport.emit(.messageReceived(peerId: peerId, envelope: prepareEnv))
        var readyEnv: FlowSyncEnvelope?
        for _ in 0..<50 {
            if let env = await harness.transport.lastSent(ofType: .handoffReady) {
                readyEnv = env
                break
            }
            try await Task.sleep(for: .milliseconds(25))
        }

        guard case .handoffReady(let ready) = readyEnv?.payload else {
            Issue.record("Expected handoff_ready to be sent")
            return
        }
        #expect(ready.ready == true)
        #expect(ready.preparedTrackId == "777")
        #expect(btBackend.isPowerOn() == true)
        // Single-point headphones must NOT be connected yet during prepare (peer still holds them)
        #expect(btBackend.recordedOpenAddresses().isEmpty)

        let commitEnv = FlowSyncEnvelope(
            senderId: peerId,
            stateRevision: 11,
            payload: .handoffCommit(HandoffCommitPayload(
                newOwnerId: harness.coordinator.localDeviceId,
                exactPositionMs: 30_500,
                wasPlaying: true,
                snapshot: nil,
                bluetoothReleased: true
            ))
        )
        await harness.transport.emit(.messageReceived(peerId: peerId, envelope: commitEnv))
        try await Task.sleep(for: .milliseconds(250))

        #expect(harness.coordinator.handoffState == .idle)
        #expect(harness.coordinator.isLocalOwner == true)
        #expect(harness.audioEngine.isRemoteControlled == false)
        #expect(await harness.rotorService.isRemoteControlled == false)
        #expect(harness.audioEngine.currentTrack?.id == "777")
        #expect(harness.audioEngine.lastAppliedMicroFadeMs == 150)
        #expect(btBackend.recordedOpenAddresses() == [Self.testHeadphones.address])
        await cleanupHarness(keychain: harness.keychain, suite: harness.defaultsSuite, coordinator: harness.coordinator, audioEngine: harness.audioEngine)
    }

    @Test("Incoming handoff_prepare stream failure sends handoff_abort and restores Bluetooth")
    @MainActor
    func testIncomingHandoffStreamFailureAbortsAndRollsBackBT() async throws {
        let btBackend = MockBluetoothBackend(powerOn: false, devices: [Self.testHeadphones])
        let harness = await makeHarness(btBackend: btBackend, streamShouldFail: true)
        defer { harness.audioEngine.cleanup() }

        let peerId = "android-peer-1"
        await harness.transport.emit(.peerConnected(peerId: peerId, peerName: "Pixel 9", capabilities: nil))
        try await Task.sleep(for: .milliseconds(30))

        let track = SyncTrackDTO(id: "888", title: "Broken Track", durationMs: 180_000)
        let snapshot = PlaybackStateSnapshot(
            activeOwnerId: peerId,
            isPlaying: true,
            positionMs: 10_000,
            durationMs: 180_000,
            playbackRate: 1.0,
            volume: 0.8,
            currentTrack: track
        )

        let prepareEnv = FlowSyncEnvelope(
            senderId: peerId,
            payload: .handoffPrepare(HandoffPreparePayload(
                targetOwnerId: harness.coordinator.localDeviceId,
                snapshot: snapshot,
                transferHeadphones: true,
                headphoneMode: .singlePointAuto,
                headphoneMac: Self.testHeadphones.address,
                timeoutMs: 2000
            ))
        )
        await harness.transport.emit(.messageReceived(peerId: peerId, envelope: prepareEnv))
        try await Task.sleep(for: .milliseconds(80))

        let abortEnv = await harness.transport.lastSent(ofType: .handoffAbort)
        guard case .handoffAbort(let abort) = abortEnv?.payload else {
            Issue.record("Expected handoff_abort on stream error")
            return
        }
        #expect(abort.reason == .streamError)
        #expect(btBackend.isPowerOn() == false)
        if case .failed(let reason, _) = harness.coordinator.handoffState {
            #expect(reason == .streamError)
        } else {
            Issue.record("Expected coordinator handoffState to be .failed(.streamError)")
        }
        await cleanupHarness(keychain: harness.keychain, suite: harness.defaultsSuite, coordinator: harness.coordinator, audioEngine: harness.audioEngine)
    }

    @Test("Mac -> Android handoff transitions to Remote Controller and suppresses Rotor telemetry & batch fetch")
    @MainActor
    func testOutgoingHandoffAndSingleActiveOwnerRotorSuppression() async throws {
        let connectedHeadphones = BluetoothDeviceSnapshot(
            address: Self.testHeadphones.address,
            name: Self.testHeadphones.name,
            isConnected: true,
            deviceClassMajor: UInt32(kBluetoothDeviceClassMajorAudio)
        )
        let btBackend = MockBluetoothBackend(powerOn: true, devices: [connectedHeadphones])
        let harness = await makeHarness(btBackend: btBackend)
        defer { harness.audioEngine.cleanup() }

        let peerId = "android-peer-1"
        await harness.transport.emit(.peerConnected(peerId: peerId, peerName: "Pixel 9", capabilities: nil))
        try await Task.sleep(for: .milliseconds(30))

        let tracks = [YMTrack(id: "101", title: "Wave Track", durationMs: 190_000)]
        harness.audioEngine.isWaveMode = true
        harness.audioEngine.setQueue(tracks, startingAt: 0)
        try await Task.sleep(for: .milliseconds(50))

        // Start Mac -> Android handoff
        let handoffTask = Task { @MainActor in
            await harness.coordinator.initiateHandoffToPeer(
                headphoneMac: connectedHeadphones.address,
                headphoneName: connectedHeadphones.name
            )
        }
        var prepareEnv: FlowSyncEnvelope?
        for _ in 0..<25 {
            if let env = await harness.transport.lastSent(ofType: .handoffPrepare) {
                prepareEnv = env
                break
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(prepareEnv != nil)

        // Android responds with handoff_ready
        let readyEnv = FlowSyncEnvelope(
            senderId: peerId,
            payload: .handoffReady(HandoffReadyPayload(ready: true, preparedTrackId: "101", preparedPositionMs: 0))
        )
        await harness.transport.emit(.messageReceived(peerId: peerId, envelope: readyEnv))
        await handoffTask.value

        var commitEnv: FlowSyncEnvelope?
        for _ in 0..<40 {
            if let env = await harness.transport.lastSent(ofType: .handoffCommit) {
                commitEnv = env
                break
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        guard case .handoffCommit(let commit) = commitEnv?.payload else {
            Issue.record("Expected handoff_commit from Mac")
            return
        }
        #expect(commit.newOwnerId == peerId)
        #expect(commit.bluetoothReleased == true)
        #expect(harness.coordinator.isRemoteControlled == true)
        #expect(harness.audioEngine.isRemoteControlled == true)
        #expect(await harness.rotorService.isRemoteControlled == true)
        #expect(btBackend.recordedClosedAddresses() == [connectedHeadphones.address])

        // Verify Single Active Owner: RotorService suppresses telemetry & fetchNextBatch in Remote Controller mode
        try await harness.rotorService.sendTrackStarted(track: tracks[0])
        try await harness.rotorService.sendTrackFinished(track: tracks[0], totalPlayedSeconds: 120)
        try await harness.rotorService.sendTrackSkipped(track: tracks[0], playedSeconds: 10)
        let batch = try await harness.rotorService.fetchNextBatch(lastTrackId: "101:0")

        #expect(batch.isEmpty)
        #expect(await harness.rotorService.suppressedTelemetryCount == 3)
        #expect(await harness.rotorService.suppressedBatchFetchCount == 1)
        await cleanupHarness(keychain: harness.keychain, suite: harness.defaultsSuite, coordinator: harness.coordinator, audioEngine: harness.audioEngine)
    }

    @Test("Clock skew RTT/2 compensation, 700ms seekLock, and Last Active Play Wins")
    @MainActor
    func testSyncClockCompensationSeekLockAndLastActivePlayWins() async throws {
        // 1. RTT/2 compensation
        let compPlaying = FlowSyncCoordinator.computeCompensatedPositionMs(
            snapshotPositionMs: 10_000,
            durationMs: 100_000,
            isPlaying: true,
            rttMs: 40.0,
            elapsedSinceAnchorSeconds: 0.5,
            playbackRate: 1.0
        )
        #expect(compPlaying == 10_520)

        let compPaused = FlowSyncCoordinator.computeCompensatedPositionMs(
            snapshotPositionMs: 10_000,
            durationMs: 100_000,
            isPlaying: false,
            rttMs: 40.0,
            elapsedSinceAnchorSeconds: 5.0
        )
        #expect(compPaused == 10_000)

        // 2. Last Active Play Wins
        let localSnap = PlaybackStateSnapshot(activeOwnerId: "mac", isPlaying: true, positionMs: 0, durationMs: 1000, playbackRate: 1, volume: 1, lastPlayActionAtMs: 1000)
        let remoteSnap = PlaybackStateSnapshot(activeOwnerId: "and", isPlaying: true, positionMs: 0, durationMs: 1000, playbackRate: 1, volume: 1, lastPlayActionAtMs: 2000)
        #expect(FlowSyncCoordinator.resolveReconnectOwner(localSnapshot: localSnap, remoteSnapshot: remoteSnap, localDeviceId: "mac", remoteDeviceId: "and") == "and")

        let localNewerSnap = PlaybackStateSnapshot(activeOwnerId: "mac", isPlaying: true, positionMs: 0, durationMs: 1000, playbackRate: 1, volume: 1, lastPlayActionAtMs: 3000)
        #expect(FlowSyncCoordinator.resolveReconnectOwner(localSnapshot: localNewerSnap, remoteSnapshot: remoteSnap, localDeviceId: "mac", remoteDeviceId: "and") == "mac")

        // Deterministic tie-breaker when both play at same timestamp: min(localDeviceId, remoteDeviceId)
        let tiedLocal = PlaybackStateSnapshot(activeOwnerId: "mac", isPlaying: true, positionMs: 0, durationMs: 1000, playbackRate: 1, volume: 1, lastPlayActionAtMs: 5000)
        let tiedRemote = PlaybackStateSnapshot(activeOwnerId: "and", isPlaying: true, positionMs: 0, durationMs: 1000, playbackRate: 1, volume: 1, lastPlayActionAtMs: 5000)
        #expect(FlowSyncCoordinator.resolveReconnectOwner(localSnapshot: tiedLocal, remoteSnapshot: tiedRemote, localDeviceId: "mac", remoteDeviceId: "and") == "and")
        #expect(FlowSyncCoordinator.resolveReconnectOwner(localSnapshot: tiedRemote, remoteSnapshot: tiedLocal, localDeviceId: "and", remoteDeviceId: "mac") == "and")

        // 3. SeekLock 700ms protects local seek from incoming state_sync overwrite
        let clock = MutableClock()
        let harness = await makeHarness(clock: clock)
        defer { harness.audioEngine.cleanup() }

        let peerId = "android-peer-1"
        await harness.transport.emit(.peerConnected(peerId: peerId, peerName: "Pixel 9", capabilities: nil))
        try await Task.sleep(for: .milliseconds(20))

        let remoteInitial = PlaybackStateSnapshot(
            activeOwnerId: peerId,
            isPlaying: true,
            positionMs: 20_000,
            durationMs: 200_000,
            playbackRate: 1.0,
            volume: 0.7,
            lastPlayActionAtMs: 5000,
            currentTrack: SyncTrackDTO(id: "300", title: "Seek Test", durationMs: 200_000)
        )
        await harness.transport.emit(.messageReceived(peerId: peerId, envelope: FlowSyncEnvelope(
            senderId: peerId,
            stateRevision: 1,
            payload: .stateSync(remoteInitial)
        )))
        try await Task.sleep(for: .milliseconds(30))
        #expect(harness.coordinator.isRemoteControlled == true)

        // User seeks to 80s -> seekLockUntil = now + 700ms
        harness.audioEngine.seek(to: 80.0)
        #expect(harness.audioEngine.progressTracker.currentTime == 80.0)

        // Incoming stale position (22s) within 700ms lock must NOT overwrite 80s
        clock.advance(seconds: 0.3)
        let duringLockSnap = PlaybackStateSnapshot(
            activeOwnerId: peerId,
            isPlaying: true,
            positionMs: 22_000,
            durationMs: 200_000,
            playbackRate: 1.0,
            volume: 0.7,
            currentTrack: SyncTrackDTO(id: "300", title: "Seek Test", durationMs: 200_000)
        )
        await harness.transport.emit(.messageReceived(peerId: peerId, envelope: FlowSyncEnvelope(
            senderId: peerId,
            stateRevision: 2,
            payload: .stateSync(duringLockSnap)
        )))
        try await Task.sleep(for: .milliseconds(20))
        #expect(harness.audioEngine.progressTracker.currentTime == 80.0)

        // After 700ms lock expires, incoming state_sync updates progress normally
        clock.advance(seconds: 0.5)
        let afterLockSnap = PlaybackStateSnapshot(
            activeOwnerId: peerId,
            isPlaying: true,
            positionMs: 82_000,
            durationMs: 200_000,
            playbackRate: 1.0,
            volume: 0.7,
            currentTrack: SyncTrackDTO(id: "300", title: "Seek Test", durationMs: 200_000)
        )
        await harness.transport.emit(.messageReceived(peerId: peerId, envelope: FlowSyncEnvelope(
            senderId: peerId,
            stateRevision: 3,
            payload: .stateSync(afterLockSnap)
        )))
        try await Task.sleep(for: .milliseconds(20))
        #expect(harness.audioEngine.progressTracker.currentTime == 82.0)
        await cleanupHarness(keychain: harness.keychain, suite: harness.defaultsSuite, coordinator: harness.coordinator, audioEngine: harness.audioEngine)
    }

    @Test("Short disconnect (< grace) is ignored and inactivity timer pauses remote display after timeout")
    @MainActor
    func testDisconnectGraceAndRemoteInactivityTimeout() async throws {
        let harness = await makeHarness()
        defer { harness.audioEngine.cleanup() }
        harness.coordinator.pauseOnRemoteLostTimeoutMinutes = 1

        let peerId = "android-peer-1"
        await harness.transport.emit(.peerConnected(peerId: peerId, peerName: "Pixel 9", capabilities: nil))
        try await Task.sleep(for: .milliseconds(20))

        let remoteSnap = PlaybackStateSnapshot(
            activeOwnerId: peerId,
            isPlaying: true,
            positionMs: 15_000,
            durationMs: 180_000,
            playbackRate: 1.0,
            volume: 0.8,
            lastPlayActionAtMs: 9000,
            currentTrack: SyncTrackDTO(id: "400", title: "Remote Track", durationMs: 180_000)
        )
        await harness.transport.emit(.messageReceived(peerId: peerId, envelope: FlowSyncEnvelope(
            senderId: peerId,
            stateRevision: 1,
            payload: .stateSync(remoteSnap)
        )))
        try await Task.sleep(for: .milliseconds(30))
        #expect(harness.audioEngine.isPlaying == true)

        // Short drop followed by quick reconnect before grace period (150ms in test config)
        await harness.transport.emit(.peerDisconnected(peerId: peerId, reason: "TEMP_WIFI_BLIP"))
        try await Task.sleep(for: .milliseconds(40))
        await harness.transport.emit(.peerConnected(peerId: peerId, peerName: "Pixel 9", capabilities: nil))
        try await Task.sleep(for: .milliseconds(160))
        #expect(harness.coordinator.connectedPeer != nil)
        #expect(harness.audioEngine.isPlaying == true)

        // Prolonged disconnect exceeds grace (150ms) + inactivity timeout (1 * 50ms) -> remote display pauses
        await harness.transport.emit(.peerDisconnected(peerId: peerId, reason: "LOST"))
        try await Task.sleep(for: .milliseconds(300))
        #expect(harness.coordinator.connectedPeer == nil)
        #expect(harness.audioEngine.isPlaying == false)
        await cleanupHarness(keychain: harness.keychain, suite: harness.defaultsSuite, coordinator: harness.coordinator, audioEngine: harness.audioEngine)
    }

    @Test("Queue window survives queue-less heartbeats and wave handoff commits next-track loader")
    @MainActor
    func testQueueWindowPreservedAcrossHeartbeatsAndWaveMoreTracksTriggered() async throws {
        let harness = await makeHarness()
        defer { harness.audioEngine.cleanup() }

        let peerId = "android-peer-1"
        await harness.transport.emit(.peerConnected(peerId: peerId, peerName: "Pixel 9", capabilities: nil))
        try await Task.sleep(for: .milliseconds(20))

        let tracks = [
            SyncTrackDTO(id: "101", title: "Track 1", durationMs: 180_000),
            SyncTrackDTO(id: "102", title: "Track 2", durationMs: 180_000),
            SyncTrackDTO(id: "103", title: "Track 3", durationMs: 180_000)
        ]
        let initialWithQueue = PlaybackStateSnapshot(
            activeOwnerId: peerId,
            isPlaying: true,
            positionMs: 10_000,
            durationMs: 180_000,
            playbackRate: 1.0,
            volume: 0.9,
            currentTrack: tracks[0],
            queueVersion: 7,
            currentQueueIndex: 0,
            totalQueueCount: 3,
            queueWindowStart: 0,
            queueWindow: tracks,
            rotorState: RotorSyncDTO(
                isWaveActive: true,
                protocolMode: .auto,
                context: WaveContextDTO(from: .myWaveDefault),
                vibe: "default"
            )
        )
        await harness.transport.emit(.messageReceived(peerId: peerId, envelope: FlowSyncEnvelope(
            senderId: peerId,
            stateRevision: 1,
            payload: .stateSync(initialWithQueue)
        )))
        try await Task.sleep(for: .milliseconds(20))
        #expect(harness.audioEngine.queue.count == 3)

        // Heartbeat with queueWindow = nil must NOT strip queue when pulling back to Mac
        let heartbeat = PlaybackStateSnapshot(
            activeOwnerId: peerId,
            isPlaying: true,
            positionMs: 32_000,
            durationMs: 180_000,
            playbackRate: 1.0,
            volume: 0.9,
            currentTrack: tracks[0],
            queueVersion: 7,
            currentQueueIndex: 0,
            totalQueueCount: 3,
            queueWindowStart: 0,
            queueWindow: nil,
            rotorState: initialWithQueue.rotorState
        )
        await harness.transport.emit(.messageReceived(peerId: peerId, envelope: FlowSyncEnvelope(
            senderId: peerId,
            stateRevision: 2,
            payload: .stateSync(heartbeat)
        )))
        try await Task.sleep(for: .milliseconds(20))
        #expect(harness.audioEngine.queue.count == 3)

        final class FlagBox: @unchecked Sendable { var value = false }
        let requestedMoreWave = FlagBox()
        harness.audioEngine.onQueueNeedsMoreTracks = {
            requestedMoreWave.value = true
        }
        await harness.audioEngine.commitPreparedHandoff(
            snapshot: PlaybackStateSnapshot(
                activeOwnerId: harness.coordinator.localDeviceId,
                isPlaying: true,
                positionMs: 32_000,
                durationMs: 180_000,
                playbackRate: 1.0,
                volume: 0.9,
                currentTrack: tracks[1],
                queueVersion: 7,
                currentQueueIndex: 1,
                totalQueueCount: 3,
                queueWindowStart: 0,
                queueWindow: tracks,
                rotorState: initialWithQueue.rotorState
            ),
            exactPositionSeconds: 32.0,
            shouldPlay: true
        )
        #expect(harness.audioEngine.queue.count == 3)
        #expect(harness.audioEngine.currentIndex == 1)
        #expect(requestedMoreWave.value == true)
        await cleanupHarness(keychain: harness.keychain, suite: harness.defaultsSuite, coordinator: harness.coordinator, audioEngine: harness.audioEngine)
    }

    @Test("SavedWavePresetStore merges remote LWW updates and deletions accurately")
    @MainActor
    func testSavedWaveLWWBidirectionalSyncAndTombstones() throws {
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("flowsync_wave_sync_\(UUID().uuidString).json")
        defer {
            try? FileManager.default.removeItem(at: tmp)
            try? FileManager.default.removeItem(at: tmp.deletingPathExtension().appendingPathExtension("tombstones.json"))
        }

        let store = SavedWavePresetStore(storageURL: tmp)
        store.loadIfNeeded(for: "uid-42")
        let anchor = SavedWaveAnchorTrack(id: "777", albumId: "888", title: "Anchor", artistName: "Artist")
        let local = store.createPreset(
            ownerUid: "uid-42",
            name: "Ночная волна",
            icon: .moon,
            accentHex: "#F2C12E",
            baseContextSeeds: ["user:onyourwave"],
            baseContextTitle: "Моя волна",
            baseFallbackStationId: "user:onyourwave",
            vibe: .defaultWave,
            anchorTracks: [anchor],
            excludedTrackIds: []
        )!

        let newerRemoteId = UUID()
        let newerUpdatedMs = Int64(Date().timeIntervalSince1970 * 1000) + 5_000
        let remoteDto = SavedWavePresetDTO(
            id: newerRemoteId.uuidString,
            ownerUid: "uid-42",
            name: "С телефона",
            iconRaw: SavedWaveIcon.sparkles.rawValue,
            baseContextSeeds: ["genre:electronic"],
            baseContextTitle: "Электроника",
            baseFallbackStationId: "genre:electronic",
            vibeRaw: "energetic",
            anchorTracks: [SavedWaveAnchorDTO(from: anchor)],
            createdAtMs: newerUpdatedMs - 1_000,
            updatedAtMs: newerUpdatedMs
        )
        let merged = store.mergeRemoteSync(
            SavedWavesSyncPayload(presets: [remoteDto], deletedPresets: []),
            ownerUid: "uid-42"
        )
        #expect(merged == true)
        #expect(store.presets.count == 2)
        #expect(store.presets.contains(where: { $0.id == newerRemoteId && $0.name == "С телефона" }))

        // Tombstone newer than local update deletes local preset
        let deleteTs = Int64(local.updatedAt.timeIntervalSince1970 * 1000) + 10_000
        let mergedDelete = store.mergeRemoteSync(
            SavedWavesSyncPayload(
                presets: [],
                deletedPresets: [SavedWaveTombstoneDTO(id: local.id.uuidString, deletedAtMs: deleteTs)]
            ),
            ownerUid: "uid-42"
        )
        #expect(mergedDelete == true)
        #expect(store.presets.count == 1)
        #expect(store.presets.first?.id == newerRemoteId)
    }

    @Test("Shared audio device pool merges Bluetooth headphones by MAC and propagates selection")
    @MainActor
    func testSharedAudioDevicePoolMergesByMacAndSelectsBluetoothHeadphones() async throws {
        let btDevice = BluetoothDeviceSnapshot(
            address: "11:22:33:44:55:66",
            name: "Sony WF-C500",
            isConnected: false,
            deviceClassMajor: UInt32(kBluetoothDeviceClassMajorAudio)
        )
        let backend = MockBluetoothBackend(powerOn: true, devices: [btDevice])
        let harness = await makeHarness(btBackend: backend)
        defer { harness.audioEngine.cleanup() }

        let peerId = "android-peer-1"
        await harness.transport.emit(.peerConnected(peerId: peerId, peerName: "Pixel 9", capabilities: nil))
        try await Task.sleep(for: .milliseconds(20))

        let remotePool = AudioPoolSyncPayload(
            devices: [
                SharedAudioDeviceDTO(
                    id: "bt:11:22:33:44:55:66",
                    name: "Sony WF-C500",
                    transport: .bluetooth,
                    hostPlatform: "android",
                    bluetoothMac: "11:22:33:44:55:66",
                    isConnectedOnMac: false,
                    isConnectedOnAndroid: true,
                    isSelected: true
                ),
                SharedAudioDeviceDTO(
                    id: "android:1",
                    name: "Динамик телефона",
                    transport: .builtIn,
                    hostPlatform: "android",
                    isConnectedOnAndroid: false
                )
            ],
            selectedHeadphoneMac: "11:22:33:44:55:66",
            selectedHeadphoneName: "Sony WF-C500"
        )
        await harness.transport.emit(.messageReceived(peerId: peerId, envelope: FlowSyncEnvelope(
            senderId: peerId,
            stateRevision: 1,
            payload: .audioPoolSync(remotePool)
        )))
        try await Task.sleep(for: .milliseconds(30))

        let mergedSony = harness.coordinator.sharedAudioPool.first(where: { $0.bluetoothMac == "11:22:33:44:55:66" })
        #expect(mergedSony != nil)
        #expect(mergedSony?.hostPlatform == "both")
        #expect(mergedSony?.isConnectedOnAndroid == true)
        #expect(harness.coordinator.preferredHeadphoneMac == "11:22:33:44:55:66")

        if let sony = mergedSony {
            await harness.coordinator.selectSharedAudioDevice(sony)
        }
        let sentEnvelopes = await harness.transport.sentEnvelopes
        let sentSelect = sentEnvelopes.contains { item in
            if case .command(let cmd) = item.envelope.payload {
                return cmd.action == .selectAudioOutput && cmd.headphoneMac == "11:22:33:44:55:66"
            }
            return false
        }
        #expect(sentSelect == true)
        await cleanupHarness(keychain: harness.keychain, suite: harness.defaultsSuite, coordinator: harness.coordinator, audioEngine: harness.audioEngine)
    }

    // MARK: - Clean BT Handoff Protocol Tests

    @Test("AudioPlayerEngine never uses CoreAudioHALPlayer (AUHAL) for Bluetooth or AirPlay outputs")
    func testShouldUseHALDisabledForBluetooth() {
        #expect(AudioPlayerEngine.shouldUseHAL(settingsUseHAL: true, resolvedTransport: .bluetooth) == false)
        #expect(AudioPlayerEngine.shouldUseHAL(settingsUseHAL: true, resolvedTransport: .airPlay) == false)
        #expect(AudioPlayerEngine.shouldUseHAL(settingsUseHAL: true, resolvedTransport: .usb) == true)
        #expect(AudioPlayerEngine.shouldUseHAL(settingsUseHAL: true, resolvedTransport: .builtIn) == true)
        #expect(AudioPlayerEngine.shouldUseHAL(settingsUseHAL: false, resolvedTransport: .usb) == false)
    }

    @Test("Clean BT Handoff: deferred idle power-off timer is cancelled by subsequent incoming handoff")
    func testDeferredIdlePowerOffCancelledOnNewHandoff() async {
        let backend = MockBluetoothBackend(powerOn: false, devices: [Self.testHeadphones])
        let timing = BluetoothHandoffTiming(
            powerReadyTimeoutMs: 500,
            powerPollIntervalMs: 10,
            connectTimeoutMs: 500,
            retryDelayMs: 20,
            routingStabilizationMs: 10,
            disconnectTimeoutMs: 400,
            rfGuardCooldownMs: 20,
            audioRouteWaitTimeoutMs: 100,
            idlePowerOffDelayMs: 250
        )
        let controller = MacBluetoothHandoffController(
            backend: backend,
            timing: timing,
            audioRouteReadyCheck: { _ in true },
            audioRouteAbsentCheck: { _ in true }
        )

        let res1 = await controller.prepareHeadphonesForIncomingHandoff(
            macAddress: Self.testHeadphones.address,
            mode: .singlePointAuto,
            autoManageBluetooth: true
        )
        #expect(res1 == .connected)

        let rel = await controller.releaseHeadphonesCleanly(
            macAddress: Self.testHeadphones.address,
            mode: .singlePointAuto,
            autoManageBluetooth: true
        )
        #expect(rel.aclDisconnected == true)
        #expect(rel.powerTurnedOff == false)
        #expect(backend.isPowerOn() == true)

        // New handoff arrives before 250ms idle timer fires -> cancels power-off
        try? await Task.sleep(for: .milliseconds(80))
        let res2 = await controller.prepareHeadphonesForIncomingHandoff(
            macAddress: Self.testHeadphones.address,
            mode: .singlePointAuto,
            autoManageBluetooth: true
        )
        #expect(res2 == .connected)

        try? await Task.sleep(for: .milliseconds(250))
        #expect(backend.isPowerOn() == true)
    }

    @Test("HandoffReadyPayload and HandoffCommitPayload preserve optional bluetoothReleased compatibility")
    func testBluetoothReleasedCodableCompatibility() throws {
        let encoder = JSONEncoder()
        let decoder = JSONDecoder()

        let readyTrue = HandoffReadyPayload(ready: true, preparedPositionMs: 1200, bluetoothReleased: true)
        let readyData = try encoder.encode(readyTrue)
        let decodedReady = try decoder.decode(HandoffReadyPayload.self, from: readyData)
        #expect(decodedReady.bluetoothReleased == true)

        let legacyReadyJson = #"{"ready":true,"preparedPositionMs":1200}"#.data(using: .utf8)!
        let decodedLegacyReady = try decoder.decode(HandoffReadyPayload.self, from: legacyReadyJson)
        #expect(decodedLegacyReady.bluetoothReleased == nil)

        let commitFalse = HandoffCommitPayload(newOwnerId: "mac-1", exactPositionMs: 3400, wasPlaying: true, bluetoothReleased: false)
        let commitData = try encoder.encode(commitFalse)
        let decodedCommit = try decoder.decode(HandoffCommitPayload.self, from: commitData)
        #expect(decodedCommit.bluetoothReleased == false)
    }

    @Test("Queue edit commands encode cleanly and reconnect resets revisionGuard while speaker fallback avoids BT abort")
    @MainActor
    func testReconnectRevisionResetRemoteSnapshotAndSpeakerFallback() async throws {
        // 1. Protocol serialization for removeQueueIndex, moveQueueItem, and 4003 timeout code
        let encoder = JSONEncoder()
        let decoder = JSONDecoder()
        #expect(FlowSyncConstants.closeCodeAuthTimeout == 4003)

        let moveCmd = CommandPayload.moveQueueItem(from: 2, to: 5)
        let moveEnv = FlowSyncEnvelope(senderId: "and-1", stateRevision: 1, payload: .command(moveCmd))
        let decodedMove = try decoder.decode(FlowSyncEnvelope.self, from: encoder.encode(moveEnv))
        if case .command(let cmd) = decodedMove.payload {
            #expect(cmd.action == .moveQueueItem)
            #expect(cmd.fromIndex == 2)
            #expect(cmd.toIndex == 5)
        } else {
            Issue.record("Expected moveQueueItem command")
        }

        let rmCmd = CommandPayload.removeQueueIndex(3)
        let rmEnv = FlowSyncEnvelope(senderId: "and-1", stateRevision: 2, payload: .command(rmCmd))
        let decodedRm = try decoder.decode(FlowSyncEnvelope.self, from: encoder.encode(rmEnv))
        if case .command(let cmd) = decodedRm.payload {
            #expect(cmd.action == .removeQueueIndex)
            #expect(cmd.index == 3)
        } else {
            Issue.record("Expected removeQueueIndex command")
        }

        // 2. Reconnect revision reset + remote snapshot non-claiming + BT unavailable fallback
        let btBackend = MockBluetoothBackend(canTogglePower: false, powerOn: false)
        let harness = await makeHarness(btBackend: btBackend)
        defer { harness.audioEngine.cleanup() }

        let peerId = "and-peer-reset"
        await harness.transport.emit(.peerConnected(peerId: peerId, peerName: "Pixel 9", capabilities: nil))
        try await Task.sleep(for: .milliseconds(20))

        // High revision state_sync from peer moves Mac to Remote Controller mode
        let snapRev10 = PlaybackStateSnapshot(
            activeOwnerId: peerId,
            isPlaying: true,
            positionMs: 12_000,
            durationMs: 180_000,
            playbackRate: 1.0,
            volume: 0.75,
            lastPlayActionAtMs: 5000,
            currentTrack: SyncTrackDTO(id: "5001", title: "Track A", durationMs: 180_000)
        )
        await harness.transport.emit(.messageReceived(peerId: peerId, envelope: FlowSyncEnvelope(
            senderId: peerId,
            stateRevision: 10,
            payload: .stateSync(snapRev10)
        )))
        try await Task.sleep(for: .milliseconds(25))
        #expect(harness.coordinator.isRemoteControlled == true)

        // While remote-controlled, Mac snapshot must not claim local playback
        let remoteModeSnap = await harness.coordinator.buildCurrentSnapshot(includeQueueWindow: false)
        #expect(remoteModeSnap.isPlaying == false)
        #expect(remoteModeSnap.currentTrack == nil)

        // Peer reconnects with reset stateRevision = 1 -> Mac must accept it
        await harness.transport.emit(.peerConnected(peerId: peerId, peerName: "Pixel 9", capabilities: nil))
        try await Task.sleep(for: .milliseconds(20))
        let snapRev1 = PlaybackStateSnapshot(
            activeOwnerId: peerId,
            isPlaying: true,
            positionMs: 3_000,
            durationMs: 190_000,
            playbackRate: 1.0,
            volume: 0.65,
            lastPlayActionAtMs: 6000,
            currentTrack: SyncTrackDTO(id: "5002", title: "Track B", durationMs: 190_000)
        )
        await harness.transport.emit(.messageReceived(peerId: peerId, envelope: FlowSyncEnvelope(
            senderId: peerId,
            stateRevision: 1,
            payload: .stateSync(snapRev1)
        )))
        try await Task.sleep(for: .milliseconds(25))
        #expect(harness.audioEngine.currentTrack?.id == "5002")

        // Push handoff to Mac when Mac Bluetooth is OFF & cannot toggle -> falls back to speakers (ready, not abort)
        let pushPrepare = HandoffPreparePayload(
            targetOwnerId: harness.coordinator.localDeviceId,
            snapshot: snapRev1,
            transferHeadphones: true,
            headphoneMode: .singlePointAuto,
            headphoneMac: Self.testHeadphones.address,
            headphoneName: Self.testHeadphones.name,
            timeoutMs: 1500
        )
        await harness.transport.emit(.messageReceived(peerId: peerId, envelope: FlowSyncEnvelope(
            senderId: peerId,
            stateRevision: 2,
            payload: .handoffPrepare(pushPrepare)
        )))

        var sentReady = false
        for _ in 0..<80 {
            let sentEnvelopes = await harness.transport.sentEnvelopes
            sentReady = sentEnvelopes.contains { item in
                if case .handoffReady(let ready) = item.envelope.payload {
                    return ready.ready
                }
                return false
            }
            if sentReady { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        #expect(sentReady == true)

        await cleanupHarness(keychain: harness.keychain, suite: harness.defaultsSuite, coordinator: harness.coordinator, audioEngine: harness.audioEngine)
    }

    @Test("VolumeLock 600ms protects local remote volume from stale state_sync rollback")
    @MainActor
    func testVolumeLockProtectsFromStaleStateSync() async throws {
        let clock = MutableClock()
        let harness = await makeHarness(clock: clock)
        defer { harness.audioEngine.cleanup() }

        let peerId = "android-vol-peer"
        await harness.transport.emit(.peerConnected(peerId: peerId, peerName: "Pixel 9", capabilities: nil))
        try await Task.sleep(for: .milliseconds(20))

        let initialSnap = PlaybackStateSnapshot(
            activeOwnerId: peerId,
            isPlaying: true,
            positionMs: 10_000,
            durationMs: 180_000,
            playbackRate: 1.0,
            volume: 0.4,
            lastPlayActionAtMs: 5000,
            currentTrack: SyncTrackDTO(id: "6001", title: "Vol Track", durationMs: 180_000)
        )
        await harness.transport.emit(.messageReceived(peerId: peerId, envelope: FlowSyncEnvelope(
            senderId: peerId,
            stateRevision: 1,
            payload: .stateSync(initialSnap)
        )))
        try await Task.sleep(for: .milliseconds(25))
        #expect(abs(harness.audioEngine.volume - 0.4) < 0.01)

        // User changes volume to 0.85 -> volumeLockUntil = now + 0.6s
        harness.audioEngine.volume = 0.85
        #expect(abs(harness.audioEngine.volume - 0.85) < 0.01)

        // Stale heartbeat with volume 0.4 arrives 0.2s later -> must NOT overwrite 0.85
        clock.advance(seconds: 0.2)
        let staleSnap = PlaybackStateSnapshot(
            activeOwnerId: peerId,
            isPlaying: true,
            positionMs: 11_000,
            durationMs: 180_000,
            playbackRate: 1.0,
            volume: 0.4,
            currentTrack: SyncTrackDTO(id: "6001", title: "Vol Track", durationMs: 180_000)
        )
        await harness.transport.emit(.messageReceived(peerId: peerId, envelope: FlowSyncEnvelope(
            senderId: peerId,
            stateRevision: 2,
            payload: .stateSync(staleSnap)
        )))
        try await Task.sleep(for: .milliseconds(25))
        #expect(abs(harness.audioEngine.volume - 0.85) < 0.01)

        // After 0.6s lock expires, incoming state_sync updates volume normally
        clock.advance(seconds: 0.5)
        let freshSnap = PlaybackStateSnapshot(
            activeOwnerId: peerId,
            isPlaying: true,
            positionMs: 12_000,
            durationMs: 180_000,
            playbackRate: 1.0,
            volume: 0.8,
            currentTrack: SyncTrackDTO(id: "6001", title: "Vol Track", durationMs: 180_000)
        )
        await harness.transport.emit(.messageReceived(peerId: peerId, envelope: FlowSyncEnvelope(
            senderId: peerId,
            stateRevision: 3,
            payload: .stateSync(freshSnap)
        )))
        try await Task.sleep(for: .milliseconds(25))
        #expect(abs(harness.audioEngine.volume - 0.8) < 0.01)

        await cleanupHarness(keychain: harness.keychain, suite: harness.defaultsSuite, coordinator: harness.coordinator, audioEngine: harness.audioEngine)
    }
}
