import Foundation
import CryptoKit

public enum FlowSyncL2capFrameType: UInt8, Sendable {
    case hello = 0x01
    case assetData = 0x02
    case assetError = 0x03
    case close = 0x04
}

public struct FlowSyncL2capHelloPayload: Codable, Sendable, Equatable {
    public let deviceId: String
    public let nonce: String

    public init(deviceId: String, nonce: String) {
        self.deviceId = deviceId
        self.nonce = nonce
    }
}

public struct FlowSyncL2capErrorPayload: Codable, Sendable, Equatable {
    public let requestId: String
    public let reason: String

    public init(requestId: String, reason: String) {
        self.requestId = requestId
        self.reason = reason
    }
}

public enum FlowSyncL2capDecodedFrame: Sendable, Equatable {
    case hello(FlowSyncL2capHelloPayload)
    case assetData(meta: L2capAssetMeta, data: Data)
    case assetError(FlowSyncL2capErrorPayload)
    case close(reason: String?)
}

/// Application-layer AES-256-GCM E2EE state for a single BLE L2CAP CoC session.
public final class FlowSyncL2capCrypto: @unchecked Sendable {
    public static let directionMacToAndroid: UInt8 = 0x11
    public static let directionAndroidToMac: UInt8 = 0x12

    private let key: SymmetricKey
    private let txDirection: UInt8
    private let rxDirection: UInt8
    private var txCounter: UInt64 = 0
    private var lastAcceptedRxCounter: UInt64 = 0
    private let lock = NSLock()

    public init(sharedSecretBase64: String, challengeNonce: String, isServer: Bool) throws {
        guard let secretBytes = Data(base64Encoded: sharedSecretBase64.trimmingCharacters(in: .whitespacesAndNewlines)),
              !secretBytes.isEmpty else {
            throw FlowSyncBleFramingError.invalidSharedSecret
        }
        var keyMaterial = Data()
        keyMaterial.append(secretBytes)
        keyMaterial.append(Data(challengeNonce.utf8))
        keyMaterial.append(Data("flowsync-v2-l2cap".utf8))
        let digest = SHA256.hash(data: keyMaterial)
        self.key = SymmetricKey(data: Data(digest))
        self.txDirection = isServer ? Self.directionMacToAndroid : Self.directionAndroidToMac
        self.rxDirection = isServer ? Self.directionAndroidToMac : Self.directionMacToAndroid
    }

    public func encrypt(_ plaintext: Data, frameType: UInt8, flags: UInt8) throws -> Data {
        lock.lock()
        defer { lock.unlock() }
        txCounter &+= 1
        let counter = txCounter
        let nonceBytes = makeNonce(direction: txDirection, counter: counter)
        let nonce = try AES.GCM.Nonce(data: nonceBytes)
        let aad = Data([FlowSyncL2capFraming.magicByte, frameType, flags, 0x00])
        let sealed = try AES.GCM.seal(plaintext, using: key, nonce: nonce, authenticating: aad)
        var out = Data(capacity: 12 + sealed.ciphertext.count + 16)
        out.append(nonceBytes)
        out.append(sealed.ciphertext)
        out.append(sealed.tag)
        return out
    }

    public func decrypt(_ payload: Data, frameType: UInt8, flags: UInt8) throws -> Data {
        guard payload.count >= 28 else {
            throw FlowSyncBleFramingError.decryptionFailed
        }
        let nonceData = payload.prefix(12)
        let direction = nonceData[nonceData.startIndex]
        guard direction == rxDirection else {
            throw FlowSyncBleFramingError.wrongDirection
        }
        var counter: UInt64 = 0
        for i in 4..<12 {
            counter = (counter << 8) | UInt64(nonceData[nonceData.startIndex + i])
        }

        lock.lock()
        let isReplay = counter <= lastAcceptedRxCounter
        lock.unlock()
        if isReplay {
            throw FlowSyncBleFramingError.replayDetected
        }

        let ciphertextAndTag = payload.dropFirst(12)
        let tagStart = ciphertextAndTag.endIndex - 16
        let ciphertext = ciphertextAndTag[ciphertextAndTag.startIndex..<tagStart]
        let tag = ciphertextAndTag[tagStart..<ciphertextAndTag.endIndex]
        let nonce = try AES.GCM.Nonce(data: nonceData)
        let aad = Data([FlowSyncL2capFraming.magicByte, frameType, flags, 0x00])
        let box = try AES.GCM.SealedBox(nonce: nonce, ciphertext: ciphertext, tag: tag)
        let plaintext = try AES.GCM.open(box, using: key, authenticating: aad)

        lock.lock()
        if counter > lastAcceptedRxCounter {
            lastAcceptedRxCounter = counter
        }
        lock.unlock()
        return plaintext
    }

    private func makeNonce(direction: UInt8, counter: UInt64) -> Data {
        var data = Data(count: 12)
        data[0] = direction
        data[1] = 0
        data[2] = 0
        data[3] = 0
        var be = counter.bigEndian
        withUnsafeBytes(of: &be) { bytes in
            data.replaceSubrange(4..<12, with: bytes)
        }
        return data
    }
}

/// Bit-exact L2CAP CoC length-prefixed framing (`0xF3` magic) shared between macOS and Android.
public enum FlowSyncL2capFraming {
    public static let magicByte: UInt8 = 0xF3
    public static let headerLength: Int = 8
    public static let flagCompressed: UInt8 = 0x01
    public static let flagEncrypted: UInt8 = 0x02
    public static let maxEncryptedBodyBytes: Int = 256 * 1024
    public static let maxDecompressedBytes: Int = 512 * 1024

    public static func encodeFrame(
        frameType: FlowSyncL2capFrameType,
        plaintext: Data,
        compress: Bool,
        crypto: FlowSyncL2capCrypto
    ) throws -> Data {
        var flags: UInt8 = flagEncrypted
        var bodyPlain = plaintext
        if compress, !plaintext.isEmpty,
           let compressed = try? FlowSyncBleFraming.compressRawDeflate(plaintext),
           compressed.count < plaintext.count {
            bodyPlain = compressed
            flags |= flagCompressed
        }

        let encrypted = try crypto.encrypt(bodyPlain, frameType: frameType.rawValue, flags: flags)
        guard encrypted.count <= maxEncryptedBodyBytes else {
            throw FlowSyncBleFramingError.payloadTooLarge
        }

        var frame = Data(capacity: headerLength + encrypted.count)
        frame.append(magicByte)
        frame.append(frameType.rawValue)
        frame.append(flags)
        frame.append(0x00)
        var lenBE = UInt32(encrypted.count).bigEndian
        withUnsafeBytes(of: &lenBE) { frame.append(contentsOf: $0) }
        frame.append(encrypted)
        return frame
    }

    public static func encodeHello(
        _ payload: FlowSyncL2capHelloPayload,
        crypto: FlowSyncL2capCrypto
    ) throws -> Data {
        let data = try JSONEncoder().encode(payload)
        return try encodeFrame(frameType: .hello, plaintext: data, compress: false, crypto: crypto)
    }

    public static func encodeAssetData(
        meta: L2capAssetMeta,
        rawBytes: Data,
        crypto: FlowSyncL2capCrypto
    ) throws -> Data {
        let metaData = try JSONEncoder().encode(meta)
        guard metaData.count <= Int(UInt16.max) else {
            throw FlowSyncBleFramingError.payloadTooLarge
        }
        var plaintext = Data(capacity: 2 + metaData.count + rawBytes.count)
        var metaLenBE = UInt16(metaData.count).bigEndian
        withUnsafeBytes(of: &metaLenBE) { plaintext.append(contentsOf: $0) }
        plaintext.append(metaData)
        plaintext.append(rawBytes)

        let shouldCompress = (meta.kind == .lyricsLrc || meta.kind == .lyricsPlain)
        return try encodeFrame(frameType: .assetData, plaintext: plaintext, compress: shouldCompress, crypto: crypto)
    }

    public static func encodeAssetError(
        _ payload: FlowSyncL2capErrorPayload,
        crypto: FlowSyncL2capCrypto
    ) throws -> Data {
        let data = try JSONEncoder().encode(payload)
        return try encodeFrame(frameType: .assetError, plaintext: data, compress: false, crypto: crypto)
    }

    public static func encodeClose(reason: String?, crypto: FlowSyncL2capCrypto) throws -> Data {
        let data = Data((reason ?? "").utf8)
        return try encodeFrame(frameType: .close, plaintext: data, compress: false, crypto: crypto)
    }

    public static func decodeFrame(
        frameTypeRaw: UInt8,
        flags: UInt8,
        encryptedBody: Data,
        crypto: FlowSyncL2capCrypto
    ) throws -> FlowSyncL2capDecodedFrame {
        guard (flags & flagEncrypted) != 0,
              let frameType = FlowSyncL2capFrameType(rawValue: frameTypeRaw) else {
            throw FlowSyncBleFramingError.decryptionFailed
        }
        guard encryptedBody.count <= maxEncryptedBodyBytes else {
            throw FlowSyncBleFramingError.payloadTooLarge
        }

        var plaintext = try crypto.decrypt(encryptedBody, frameType: frameTypeRaw, flags: flags)
        if (flags & flagCompressed) != 0 {
            plaintext = try FlowSyncBleFraming.decompressRawDeflate(plaintext, maxOutputBytes: maxDecompressedBytes)
        }

        let decoder = JSONDecoder()
        switch frameType {
        case .hello:
            return .hello(try decoder.decode(FlowSyncL2capHelloPayload.self, from: plaintext))
        case .assetData:
            guard plaintext.count >= 2 else {
                throw FlowSyncBleFramingError.decryptionFailed
            }
            let metaLen = Int(UInt16(plaintext[plaintext.startIndex]) << 8 | UInt16(plaintext[plaintext.startIndex + 1]))
            guard plaintext.count >= 2 + metaLen else {
                throw FlowSyncBleFramingError.decryptionFailed
            }
            let metaStart = plaintext.startIndex + 2
            let metaEnd = metaStart + metaLen
            let meta = try decoder.decode(L2capAssetMeta.self, from: plaintext[metaStart..<metaEnd])
            let rawBytes = Data(plaintext[metaEnd..<plaintext.endIndex])
            return .assetData(meta: meta, data: rawBytes)
        case .assetError:
            return .assetError(try decoder.decode(FlowSyncL2capErrorPayload.self, from: plaintext))
        case .close:
            let reason = String(data: plaintext, encoding: .utf8)
            return .close(reason: reason?.isEmpty == true ? nil : reason)
        }
    }
}

/// Incremental stream reader for length-prefixed `0xF3` L2CAP frames.
public final class FlowSyncL2capStreamParser {
    private var buffer = Data()

    public init() {}

    public func append(_ data: Data) {
        buffer.append(data)
    }

    public func nextFrameHeaderAndBody() throws -> (frameType: UInt8, flags: UInt8, body: Data)? {
        guard buffer.count >= FlowSyncL2capFraming.headerLength else { return nil }
        let start = buffer.startIndex
        guard buffer[start] == FlowSyncL2capFraming.magicByte else {
            buffer.removeAll(keepingCapacity: false)
            throw FlowSyncBleFramingError.decryptionFailed
        }
        let frameType = buffer[start + 1]
        let flags = buffer[start + 2]
        let bodyLen = (Int(buffer[start + 4]) << 24) |
                      (Int(buffer[start + 5]) << 16) |
                      (Int(buffer[start + 6]) << 8) |
                      Int(buffer[start + 7])
        guard bodyLen >= 0 && bodyLen <= FlowSyncL2capFraming.maxEncryptedBodyBytes else {
            buffer.removeAll(keepingCapacity: false)
            throw FlowSyncBleFramingError.payloadTooLarge
        }
        let totalLen = FlowSyncL2capFraming.headerLength + bodyLen
        guard buffer.count >= totalLen else { return nil }
        let body = Data(buffer[(start + FlowSyncL2capFraming.headerLength)..<(start + totalLen)])
        buffer.removeFirst(totalLen)
        return (frameType, flags, body)
    }

    public func reset() {
        buffer.removeAll(keepingCapacity: false)
    }
}
