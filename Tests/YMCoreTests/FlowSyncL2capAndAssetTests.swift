import AppKit
import Foundation
import Testing
@testable import YMCore

@Suite("FlowSync v2.1 L2CAP Framing & Asset Manager Tests")
struct FlowSyncL2capAndAssetTests {

    // MARK: - 1. L2CAP Framing & E2EE

    @Test("L2CAP 0xF3 frame round-trip with 32KB JPEG (uncompressed) and LRC (compressed)")
    func testL2capRoundTripAndCompressionFlags() throws {
        let secret = Data(repeating: 0x5A, count: 32).base64EncodedString()
        let nonce = "test-l2cap-nonce-123"
        let tx = try FlowSyncL2capCrypto(sharedSecretBase64: secret, challengeNonce: nonce, isServer: true)
        let rx = try FlowSyncL2capCrypto(sharedSecretBase64: secret, challengeNonce: nonce, isServer: false)

        // 1) 32 KB cover JPEG -> FLAG_COMPRESSED must be 0
        let jpegBytes = Data((0..<(32 * 1024)).map { UInt8($0 & 0xFF) })
        let coverMeta = L2capAssetMeta(
            requestId: "req-cover-1",
            kind: .cover,
            trackId: "12345",
            coverUri: "avatars.yandex.net/get-music-content/1/2/%%",
            mimeType: "image/jpeg"
        )
        let coverFrame = try FlowSyncL2capFraming.encodeAssetData(meta: coverMeta, rawBytes: jpegBytes, crypto: tx)
        #expect(coverFrame[0] == FlowSyncL2capFraming.magicByte)
        #expect(coverFrame[1] == FlowSyncL2capFrameType.assetData.rawValue)
        #expect((coverFrame[2] & FlowSyncL2capFraming.flagEncrypted) != 0)
        #expect((coverFrame[2] & FlowSyncL2capFraming.flagCompressed) == 0)

        let parser = FlowSyncL2capStreamParser()
        parser.append(coverFrame)
        let parsed1 = try parser.nextFrameHeaderAndBody()
        #expect(parsed1 != nil)
        let decoded1 = try FlowSyncL2capFraming.decodeFrame(
            frameTypeRaw: parsed1!.frameType,
            flags: parsed1!.flags,
            encryptedBody: parsed1!.body,
            crypto: rx
        )
        #expect(decoded1 == .assetData(meta: coverMeta, data: jpegBytes))

        // 2) LRC text -> FLAG_COMPRESSED must be 1
        let lrcText = String(repeating: "[00:12.34] La la la FlowSync v2.1\n", count: 30)
        let lrcBytes = Data(lrcText.utf8)
        let lrcMeta = L2capAssetMeta(
            requestId: "req-lrc-1",
            kind: .lyricsLrc,
            trackId: "12345",
            coverUri: nil,
            mimeType: "text/plain; charset=utf-8"
        )
        let lrcFrame = try FlowSyncL2capFraming.encodeAssetData(meta: lrcMeta, rawBytes: lrcBytes, crypto: tx)
        #expect((lrcFrame[2] & FlowSyncL2capFraming.flagCompressed) != 0)

        parser.append(lrcFrame)
        let parsed2 = try parser.nextFrameHeaderAndBody()
        #expect(parsed2 != nil)
        let decoded2 = try FlowSyncL2capFraming.decodeFrame(
            frameTypeRaw: parsed2!.frameType,
            flags: parsed2!.flags,
            encryptedBody: parsed2!.body,
            crypto: rx
        )
        #expect(decoded2 == .assetData(meta: lrcMeta, data: lrcBytes))
    }

    @Test("L2CAP rejects replay, wrongDirection, and oversized >256KB body")
    func testL2capSecurityChecks() throws {
        let secret = Data(repeating: 0x3C, count: 32).base64EncodedString()
        let nonce = "nonce-sec"
        let tx = try FlowSyncL2capCrypto(sharedSecretBase64: secret, challengeNonce: nonce, isServer: true)
        let rx = try FlowSyncL2capCrypto(sharedSecretBase64: secret, challengeNonce: nonce, isServer: false)

        let meta = L2capAssetMeta(requestId: "r1", kind: .coverThumb, trackId: "1", mimeType: "image/jpeg")
        let frame = try FlowSyncL2capFraming.encodeAssetData(meta: meta, rawBytes: Data([1, 2, 3]), crypto: tx)

        let parser = FlowSyncL2capStreamParser()
        parser.append(frame)
        let parsed = try parser.nextFrameHeaderAndBody()!
        _ = try FlowSyncL2capFraming.decodeFrame(
            frameTypeRaw: parsed.frameType,
            flags: parsed.flags,
            encryptedBody: parsed.body,
            crypto: rx
        )

        // Replay must fail
        #expect(throws: FlowSyncBleFramingError.replayDetected) {
            _ = try FlowSyncL2capFraming.decodeFrame(
                frameTypeRaw: parsed.frameType,
                flags: parsed.flags,
                encryptedBody: parsed.body,
                crypto: rx
            )
        }

        // Wrong direction (same side decrypting its own packet)
        #expect(throws: FlowSyncBleFramingError.wrongDirection) {
            _ = try FlowSyncL2capFraming.decodeFrame(
                frameTypeRaw: parsed.frameType,
                flags: parsed.flags,
                encryptedBody: parsed.body,
                crypto: tx
            )
        }

        // Oversized > 256 KB
        var oversized = Data(count: 8)
        oversized[0] = FlowSyncL2capFraming.magicByte
        oversized[1] = FlowSyncL2capFrameType.assetData.rawValue
        oversized[2] = FlowSyncL2capFraming.flagEncrypted
        var bigLen = UInt32(FlowSyncL2capFraming.maxEncryptedBodyBytes + 1).bigEndian
        withUnsafeBytes(of: &bigLen) { oversized.replaceSubrange(4..<8, with: $0) }
        let p2 = FlowSyncL2capStreamParser()
        p2.append(oversized)
        #expect(throws: FlowSyncBleFramingError.payloadTooLarge) {
            _ = try p2.nextFrameHeaderAndBody()
        }
    }

    // MARK: - 2. FlowSyncAssetManager Deduplication & Negative Cache

    @Test("AssetManager deduplicates 3 concurrent cover requests into 1, caches NOT_FOUND, and does NOT cache BUSY_HANDOFF")
    func testAssetManagerDedupAndNegativeCache() async {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("flowsync_asset_test_\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let mgr = FlowSyncAssetManager(cacheDir: tmpDir)
        actor Counter {
            var requests: [AssetRequestPayload] = []
            func append(_ r: AssetRequestPayload) { requests.append(r) }
            func count() -> Int { requests.count }
            func last() -> AssetRequestPayload? { requests.last }
        }
        let counter = Counter()

        await mgr.setRequestSender { req in
            await counter.append(req)
            Task {
                try? await Task.sleep(for: .milliseconds(30))
                if req.trackId == "100" {
                    await mgr.handleIncomingAssetResponse(
                        AssetResponsePayload(
                            requestId: req.requestId,
                            kind: req.kind,
                            trackId: req.trackId,
                            coverUri: req.coverUri,
                            found: true,
                            mimeType: "image/jpeg",
                            dataBase64: Data([0xFF, 0xD8, 0xFF]).base64EncodedString()
                        )
                    )
                } else if req.trackId == "404" {
                    await mgr.handleIncomingAssetResponse(
                        AssetResponsePayload(
                            requestId: req.requestId,
                            kind: req.kind,
                            trackId: req.trackId,
                            coverUri: req.coverUri,
                            found: false,
                            errorReason: "NOT_FOUND"
                        )
                    )
                } else if req.trackId == "503" {
                    await mgr.handleIncomingAssetResponse(
                        AssetResponsePayload(
                            requestId: req.requestId,
                            kind: req.kind,
                            trackId: req.trackId,
                            coverUri: req.coverUri,
                            found: false,
                            errorReason: "BUSY_HANDOFF"
                        )
                    )
                }
            }
            return true
        }

        // 1) 3 parallel requests for same coverUri -> exactly 1 asset_request
        async let c1 = mgr.fetchCoverFromPeer(trackId: "100", coverUri: "uri/100", preferL2cap: false)
        async let c2 = mgr.fetchCoverFromPeer(trackId: "100", coverUri: "uri/100", preferL2cap: false)
        async let c3 = mgr.fetchCoverFromPeer(trackId: "100", coverUri: "uri/100", preferL2cap: false)
        let (r1, r2, r3) = await (c1, c2, c3)
        #expect(r1 == Data([0xFF, 0xD8, 0xFF]))
        #expect(r2 == r1)
        #expect(r3 == r1)
        #expect(await counter.count() == 1)

        // 2) NOT_FOUND is cached -> second call does NOT send a new request
        let nf1 = await mgr.fetchCoverFromPeer(trackId: "404", coverUri: "uri/404", preferL2cap: false)
        let countAfterNf1 = await counter.count()
        let nf2 = await mgr.fetchCoverFromPeer(trackId: "404", coverUri: "uri/404", preferL2cap: false)
        #expect(nf1 == nil)
        #expect(nf2 == nil)
        #expect(await counter.count() == countAfterNf1)

        // 3) BUSY_HANDOFF is NOT cached -> second call DOES send a new request
        let bh1 = await mgr.fetchCoverFromPeer(trackId: "503", coverUri: "uri/503", preferL2cap: false)
        let countAfterBh1 = await counter.count()
        let bh2 = await mgr.fetchCoverFromPeer(trackId: "503", coverUri: "uri/503", preferL2cap: false)
        #expect(bh1 == nil)
        #expect(bh2 == nil)
        #expect(await counter.count() == countAfterBh1 + 1)
    }

    @Test("prepareCoverForRequest keeps high-res cover for .lan and compresses <= 14KB for .bleGatt")
    func testPrepareCoverForRequestLanVsBleGatt() async {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("flowsync_cover_test_\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let mgr = FlowSyncAssetManager(cacheDir: tmpDir)

        // Create a 600x600 noisy JPEG > 60 KB
        let width = 600
        let height = 600
        let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: width,
            pixelsHigh: height,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: width * 4,
            bitsPerPixel: 32
        )!
        if let bitmapData = rep.bitmapData {
            for i in 0..<(width * height * 4) {
                bitmapData[i] = UInt8((i * 37 + (i / 17)) & 0xFF)
            }
        }
        let sourceJpeg = rep.representation(using: .jpeg, properties: [.compressionFactor: 0.92])!
        #expect(sourceJpeg.count > 48 * 1024)

        let req = AssetRequestPayload(
            requestId: "req-cover-lan-test",
            kind: .cover,
            trackId: "999",
            coverUri: "avatars.yandex.net/get-music-content/1/2/%%",
            maxDimensionPx: 600,
            preferL2cap: false
        )

        let lanPrepared = await mgr.prepareCoverForRequest(req, channel: .lan, sourceDataOverride: sourceJpeg)
        #expect(lanPrepared != nil)
        if let lanData = lanPrepared?.jpegData {
            #expect(lanData.count > 48 * 1024)
            let lanRep = NSBitmapImageRep(data: lanData)
            #expect(lanRep?.pixelsWide == 600)
            #expect(lanRep?.pixelsHigh == 600)
        }

        let gattPrepared = await mgr.prepareCoverForRequest(req, channel: .bleGatt, sourceDataOverride: sourceJpeg)
        #expect(gattPrepared != nil)
        if let gattData = gattPrepared?.jpegData {
            #expect(gattData.count <= 14 * 1024)
            let gattRep = NSBitmapImageRep(data: gattData)
            #expect((gattRep?.pixelsWide ?? 999) <= 192)
        }
    }
}
