import Testing
import Foundation
import CryptoKit
@testable import YMCore

@Suite("FlowSync v2 BLE Framing, Hybrid Transport & BT Power Protection")
struct FlowSyncV2BleTests {

    private static let fixedSecretBase64 = "MDEyMzQ1Njc4OWFiY2RlZjAxMjM0NTY3ODlhYmNkZWY="
    private static let fixedNonce = "Zmxvd3N5bmNub25jZTE2"
    private static let fixedVectorJson = """
    {"v":1,"type":"command","msgId":"vec-1","replyTo":null,"senderId":"android-1","stateRevision":42,"sentAtMs":1700000000000,"payload":{"action":"play","note":"Cross-platform FlowSync v2 Raw DEFLATE + AES-256-GCM test vector repeated repeated repeated repeated repeated"}}
    """

    // MARK: - 1. Framing & Chunking

    @Test("Small packet (<160B) round-trips without compression")
    func testSmallUncompressedRoundTrip() throws {
        let smallJson = Data(#"{"v":1,"type":"ping","msgId":"m1","senderId":"mac-1","stateRevision":1,"sentAtMs":100,"payload":{"clientTimeMs":100}}"#.utf8)
        #expect(smallJson.count < FlowSyncBleFraming.compressionThresholdBytes)

        let txCrypto = try FlowSyncBleCrypto(sharedSecretBase64: Self.fixedSecretBase64, challengeNonce: Self.fixedNonce, isServer: true)
        let rxCrypto = try FlowSyncBleCrypto(sharedSecretBase64: Self.fixedSecretBase64, challengeNonce: Self.fixedNonce, isServer: false)

        let chunks = try FlowSyncBleFraming.encode(
            envelopeData: smallJson,
            highPriority: true,
            msgSeq: 7,
            negotiatedMtu: 247,
            crypto: txCrypto
        )
        #expect(chunks.count == 1)
        let flags = chunks[0][1]
        #expect((flags & FlowSyncBleFraming.flagCompressed) == 0)
        #expect((flags & FlowSyncBleFraming.flagEncrypted) != 0)
        #expect((flags & FlowSyncBleFraming.flagHighPriority) != 0)

        let reassembler = FlowSyncBleReassembler()
        let decoded = try reassembler.feed(chunks[0], crypto: rxCrypto)
        #expect(decoded == smallJson)
    }

    @Test("Large PlaybackStateSnapshot with 31 tracks round-trips with Raw DEFLATE")
    func testLargeSnapshotCompressedRoundTrip() throws {
        let tracks = (0..<31).map { idx in
            SyncTrackDTO(
                id: "track-\(idx)",
                albumId: "album-\(idx)",
                title: "Song Title \(idx) with enough characters to compress",
                version: nil,
                artistNames: ["Artist \(idx)"],
                artistIds: ["artist-\(idx)"],
                coverUri: "avatars.yandex.net/get-music-content/\(idx)/%%",
                durationMs: 210_000,
                hasLyrics: true,
                isLiked: idx % 2 == 0
            )
        }
        let snapshot = PlaybackStateSnapshot(
            activeOwnerId: "mac-1",
            isPlaying: true,
            isBuffering: false,
            positionMs: 45_000,
            durationMs: 210_000,
            playbackRate: 1.0,
            volume: 0.75,
            isVolumeFixed: false,
            repeatMode: .off,
            isShuffled: false,
            currentTrack: tracks.first,
            queueVersion: 3,
            totalQueueCount: 31,
            queueWindowStart: 0,
            queueWindow: tracks
        )
        let env = FlowSyncEnvelope(senderId: "mac-1", stateRevision: 10, sentAtMs: 123456, payload: .stateSync(snapshot))
        let jsonData = try JSONEncoder().encode(env)
        #expect(jsonData.count > 4000)

        let txCrypto = try FlowSyncBleCrypto(sharedSecretBase64: Self.fixedSecretBase64, challengeNonce: Self.fixedNonce, isServer: true)
        let rxCrypto = try FlowSyncBleCrypto(sharedSecretBase64: Self.fixedSecretBase64, challengeNonce: Self.fixedNonce, isServer: false)

        let chunks = try FlowSyncBleFraming.encode(
            envelopeData: jsonData,
            highPriority: false,
            msgSeq: 12,
            negotiatedMtu: 185,
            crypto: txCrypto
        )
        #expect(chunks.count >= 2)
        #expect((chunks[0][1] & FlowSyncBleFraming.flagCompressed) != 0)

        let reassembler = FlowSyncBleReassembler()
        var result: Data?
        for chunk in chunks {
            result = try reassembler.feed(chunk, crypto: rxCrypto)
        }
        #expect(result == jsonData)
    }

    @Test("Cross-platform vector: Raw DEFLATE RFC 1951 + AES-256-GCM + 8B BE header")
    func testCrossPlatformVector() throws {
        let jsonData = Data(Self.fixedVectorJson.utf8)
        let rawDeflate = try FlowSyncBleFraming.compressRawDeflate(jsonData)
        // Raw DEFLATE does NOT start with 0x78 zlib header
        #expect(rawDeflate.first != 0x78)
        #expect(rawDeflate.count < jsonData.count)

        let androidTx = try FlowSyncBleCrypto(sharedSecretBase64: Self.fixedSecretBase64, challengeNonce: Self.fixedNonce, isServer: false)
        let macRx = try FlowSyncBleCrypto(sharedSecretBase64: Self.fixedSecretBase64, challengeNonce: Self.fixedNonce, isServer: true)

        let chunks = try FlowSyncBleFraming.encode(
            envelopeData: jsonData,
            highPriority: true,
            msgSeq: 0x0102,
            negotiatedMtu: 247,
            crypto: androidTx
        )
        #expect(chunks.count == 1)
        let frame = chunks[0]
        #expect(frame[0] == 0xF2)
        #expect(frame[1] == 0x07) // COMPRESSED | ENCRYPTED | HIGH_PRIORITY
        #expect(frame[2] == 0x01 && frame[3] == 0x02) // msgSeq BE
        #expect(frame[4] == 0x00 && frame[5] == 0x00) // chunkIndex 0
        #expect(frame[6] == 0x00 && frame[7] == 0x01) // totalChunks 1
        // Nonce direction byte for Android->Mac must be 0x02, counter 1
        #expect(frame[8] == 0x02)
        #expect(frame[19] == 0x01)

        let reassembler = FlowSyncBleReassembler()
        let decoded = try reassembler.feed(frame, crypto: macRx)
        #expect(decoded == jsonData)
    }

    @Test("Minimum MTU=23 splits into >300 chunks with 16-bit indices")
    func testMinimumMtuManyChunks() throws {
        // Truly incompressible bytes (> 3700 bytes -> at 12 bytes/chunk gives > 308 chunks)
        var raw = Data(count: 3800)
        var state: UInt64 = 0x123456789ABCDEF0
        for i in 0..<raw.count {
            state ^= state << 13
            state ^= state >> 7
            state ^= state << 17
            raw[i] = UInt8(truncatingIfNeeded: state)
        }
        let chunks = try FlowSyncBleFraming.encode(
            envelopeData: raw,
            highPriority: false,
            msgSeq: 99,
            negotiatedMtu: 23,
            crypto: nil
        )
        #expect(chunks.count > 300)
        for chunk in chunks {
            #expect(chunk.count <= 20)
        }

        let reassembler = FlowSyncBleReassembler()
        var decoded: Data?
        for chunk in chunks.reversed() {
            decoded = try reassembler.feed(chunk, crypto: nil)
        }
        #expect(decoded == raw)
    }

    @Test("Reassembler handles out-of-order, duplicates, bad magic, and expired buffers")
    func testReassemblerEdgeCases() throws {
        let payload = Data(repeating: 0x41, count: 120)
        let chunks = try FlowSyncBleFraming.encode(
            envelopeData: payload,
            highPriority: false,
            msgSeq: 5,
            negotiatedMtu: 23, // 12B/chunk -> 10 chunks
            crypto: nil
        )
        #expect(chunks.count == 10)

        let reassembler = FlowSyncBleReassembler()
        // Corrupt magic byte is ignored
        var badMagic = chunks[0]
        badMagic[0] = 0xAA
        #expect(try reassembler.feed(badMagic, now: 1.0, crypto: nil) == nil)
        #expect(reassembler.activeBufferCount == 0)

        // Feed chunk 0 at t=1.0, then expire at t=15.0
        #expect(try reassembler.feed(chunks[0], now: 1.0, crypto: nil) == nil)
        #expect(reassembler.activeBufferCount == 1)
        // Feed a different seq at t=15.0 -> prunes expired seq 5
        let other = try FlowSyncBleFraming.encode(envelopeData: Data([1, 2, 3]), highPriority: false, msgSeq: 6, negotiatedMtu: 247, crypto: nil)
        #expect(try reassembler.feed(other[0], now: 15.0, crypto: nil) == Data([1, 2, 3]))
        #expect(reassembler.activeBufferCount == 0)

        // Out-of-order + duplicate chunk
        #expect(try reassembler.feed(chunks[2], now: 20.0, crypto: nil) == nil)
        #expect(try reassembler.feed(chunks[2], now: 20.1, crypto: nil) == nil) // duplicate ignored
        var out: Data?
        for idx in chunks.indices where idx != 2 {
            out = try reassembler.feed(chunks[idx], now: 20.2, crypto: nil)
        }
        #expect(out == payload)
    }

    @Test("Replay protection rejects duplicate or lower rxCounter")
    func testReplayProtection() throws {
        let tx = try FlowSyncBleCrypto(sharedSecretBase64: Self.fixedSecretBase64, challengeNonce: Self.fixedNonce, isServer: true)
        let rx = try FlowSyncBleCrypto(sharedSecretBase64: Self.fixedSecretBase64, challengeNonce: Self.fixedNonce, isServer: false)

        let json = Data(#"{"v":1}"#.utf8)
        let chunks1 = try FlowSyncBleFraming.encode(envelopeData: json, highPriority: true, msgSeq: 1, negotiatedMtu: 247, crypto: tx)
        let chunks2 = try FlowSyncBleFraming.encode(envelopeData: json, highPriority: true, msgSeq: 2, negotiatedMtu: 247, crypto: tx)

        let r = FlowSyncBleReassembler()
        #expect(try r.feed(chunks2[0], crypto: rx) == json) // counter = 2 accepted

        // Replaying counter = 1 or counter = 2 must fail
        #expect(throws: FlowSyncBleFramingError.replayDetected) {
            _ = try r.feed(chunks1[0], crypto: rx)
        }
        #expect(throws: FlowSyncBleFramingError.replayDetected) {
            _ = try r.feed(chunks2[0], crypto: rx)
        }
    }

    // MARK: - 2. CompositeFlowSyncTransport & BLE TX Queue

    private actor MockTransport: FlowSyncTransport {
        nonisolated let events: AsyncStream<FlowSyncTransportEvent>
        private nonisolated let cont: AsyncStream<FlowSyncTransportEvent>.Continuation
        var sentEnvelopes: [FlowSyncEnvelope] = []

        init() {
            let (s, c) = AsyncStream.makeStream(of: FlowSyncTransportEvent.self)
            self.events = s
            self.cont = c
        }

        func start() async throws {}
        func stop() async {}
        func send(_ envelope: FlowSyncEnvelope, to peerId: String?) async throws {
            sentEnvelopes.append(envelope)
        }
        func disconnectPeer(_ peerId: String, code: UInt16, reason: String?) async {}

        func emit(_ event: FlowSyncTransportEvent) {
            cont.yield(event)
        }
    }

    @Test("CompositeFlowSyncTransport switches LAN <-> BLE seamlessly and deduplicates msgId")
    func testCompositeSeamlessSwitchAndDedupe() async throws {
        let lan = MockTransport()
        let ble = MockTransport()
        let composite = CompositeFlowSyncTransport(lanTransport: lan, bleTransport: ble)
        try await composite.start()

        let collector = Task<[FlowSyncTransportEvent], Never> {
            var collected: [FlowSyncTransportEvent] = []
            for await ev in composite.events {
                collected.append(ev)
                if collected.count >= 6 { break }
            }
            return collected
        }

        await ble.emit(.peerConnected(peerId: "p1", peerName: "Phone", capabilities: nil))
        try await Task.sleep(for: .milliseconds(30))
        await lan.emit(.peerConnected(peerId: "p1", peerName: "Phone", capabilities: nil))
        try await Task.sleep(for: .milliseconds(30))

        // Duplicate msgId sent over both LAN and BLE
        let cmd = FlowSyncEnvelope(msgId: "dup-1", senderId: "p1", payload: .command(CommandPayload.next()))
        await lan.emit(.messageReceived(peerId: "p1", envelope: cmd))
        await ble.emit(.messageReceived(peerId: "p1", envelope: cmd))
        try await Task.sleep(for: .milliseconds(30))

        // LAN drops while BLE is still connected -> NO peerDisconnected, switches to BLE
        await lan.emit(.peerDisconnected(peerId: "p1", reason: "WIFI_LOST"))
        try await Task.sleep(for: .milliseconds(50))
        collector.cancel()
        let receivedEvents = await collector.value

        let disconnectCount = receivedEvents.filter {
            if case .peerDisconnected = $0 { return true }
            return false
        }.count
        #expect(disconnectCount == 0)

        let msgCount = receivedEvents.filter {
            if case .messageReceived(_, let env) = $0, env.msgId == "dup-1" { return true }
            return false
        }.count
        #expect(msgCount == 1)

        let active = await composite.activeChannel(for: "p1")
        #expect(active == .ble)
        await composite.stop()
    }

    @Test("BLE TX queue prioritizes commands and coalesces unsent state_sync")
    func testBleTxQueuePriorityAndCoalescing() {
        var queue = FlowSyncBleTxQueue()
        queue.enqueue(messageType: .stateSync, stateRevision: 1, hasQueueWindow: true, highPriority: false, chunks: [Data([1])])
        queue.enqueue(messageType: .stateSync, stateRevision: 2, hasQueueWindow: false, highPriority: false, chunks: [Data([2])])
        queue.enqueue(messageType: .stateSync, stateRevision: 3, hasQueueWindow: true, highPriority: false, chunks: [Data([3])])
        queue.enqueue(messageType: .command, stateRevision: 3, hasQueueWindow: false, highPriority: true, chunks: [Data([99])])

        // High priority command must come out first
        #expect(queue.peekNextChunk() == Data([99]))
        queue.popNextChunk()
        // Old state_sync(rev 1, hasWindow=true) was NOT overwritten by rev 2 (no window),
        // then WAS overwritten by rev 3 (hasWindow=true)
        #expect(queue.peekNextChunk() == Data([3]))
        queue.popNextChunk()
        // Rev 2 remained as separate item or was skipped? Since rev 1 had window and rev 2 didn't, rev 2 was appended, rev 3 replaced rev 1.
        #expect(queue.peekNextChunk() == Data([2]))
    }

    // MARK: - 3. macOS Bluetooth Power Protection

    @Test("shouldDisableBluetooth returns false when hasActiveBleSyncSession is true")
    func testShouldDisableBluetoothProtectsActiveBleSync() {
        let allowedWithoutBle = MacBluetoothHandoffController.shouldDisableBluetooth(
            autoManageBluetooth: true,
            didFlowEnableBluetooth: true,
            canToggleBluetoothPower: true,
            pairedDevices: [],
            excludingAudioAddress: nil,
            hasActiveBleSyncSession: false
        )
        #expect(allowedWithoutBle == true)

        let allowedWithBle = MacBluetoothHandoffController.shouldDisableBluetooth(
            autoManageBluetooth: true,
            didFlowEnableBluetooth: true,
            canToggleBluetoothPower: true,
            pairedDevices: [],
            excludingAudioAddress: nil,
            hasActiveBleSyncSession: true
        )
        #expect(allowedWithBle == false)
    }

    @Test("CompositeFlowSyncTransport routes traffic immediately to BLE when BLE attaches over zombie LAN")
    func testCompositeRoutesImmediatelyToBleOverZombieLan() async throws {
        let lan = MockTransport()
        let ble = MockTransport()
        let composite = CompositeFlowSyncTransport(lanTransport: lan, bleTransport: ble)
        try await composite.start()

        await lan.emit(.peerConnected(peerId: "p1", peerName: "Phone", capabilities: nil))
        try await Task.sleep(for: .milliseconds(30))
        #expect(await composite.activeChannel(for: "p1") == .lan)

        // BLE attaches while LAN is still listed (zombie LAN)
        await ble.emit(.peerConnected(peerId: "p1", peerName: "Phone", capabilities: nil))
        try await Task.sleep(for: .milliseconds(30))
        #expect(await composite.activeChannel(for: "p1") == .ble)

        let ack = FlowSyncEnvelope(replyTo: "m1", senderId: "mac", payload: .ack(AckPayload(status: "ok")))
        try await composite.send(ack, to: "p1")
        let bleSentCount = await ble.sentEnvelopes.count
        let lanSentCount = await lan.sentEnvelopes.count
        #expect(bleSentCount == 1)
        #expect(lanSentCount == 0)

        await composite.stop()
    }
}
