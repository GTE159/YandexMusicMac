import Foundation
import CryptoKit
import Compression

public enum FlowSyncBleFramingError: Error, LocalizedError, Sendable, Equatable {
    case invalidSharedSecret
    case encryptionFailed
    case decryptionFailed
    case replayDetected
    case wrongDirection
    case compressionFailed
    case decompressionFailed
    case payloadTooLarge
    case tooManyChunks

    public var errorDescription: String? {
        switch self {
        case .invalidSharedSecret: return "Invalid FlowSync shared secret."
        case .encryptionFailed: return "FlowSync BLE encryption failed."
        case .decryptionFailed: return "FlowSync BLE decryption failed."
        case .replayDetected: return "FlowSync BLE replay packet rejected."
        case .wrongDirection: return "FlowSync BLE packet direction mismatch."
        case .compressionFailed: return "FlowSync BLE compression failed."
        case .decompressionFailed: return "FlowSync BLE decompression failed."
        case .payloadTooLarge: return "FlowSync BLE payload exceeds safety limit."
        case .tooManyChunks: return "FlowSync BLE message exceeds maximum chunk count."
        }
    }
}

/// Application-layer AES-256-GCM E2EE state for a single authenticated BLE GATT session.
public final class FlowSyncBleCrypto: @unchecked Sendable {
    public static let directionMacToAndroid: UInt8 = 0x01
    public static let directionAndroidToMac: UInt8 = 0x02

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
        keyMaterial.append(Data("flowsync-v2-ble".utf8))
        let digest = SHA256.hash(data: keyMaterial)
        self.key = SymmetricKey(data: Data(digest))
        self.txDirection = isServer ? Self.directionMacToAndroid : Self.directionAndroidToMac
        self.rxDirection = isServer ? Self.directionAndroidToMac : Self.directionMacToAndroid
    }

    public func encrypt(_ plaintext: Data, flags: UInt8) throws -> Data {
        lock.lock()
        defer { lock.unlock() }
        txCounter &+= 1
        let counter = txCounter
        let nonceBytes = makeNonce(direction: txDirection, counter: counter)
        let nonce = try AES.GCM.Nonce(data: nonceBytes)
        let aad = Data([FlowSyncBleFraming.magicByte, flags])
        let sealed = try AES.GCM.seal(plaintext, using: key, nonce: nonce, authenticating: aad)
        var out = Data(capacity: 12 + sealed.ciphertext.count + 16)
        out.append(nonceBytes)
        out.append(sealed.ciphertext)
        out.append(sealed.tag)
        return out
    }

    public func decrypt(_ payload: Data, flags: UInt8) throws -> Data {
        guard payload.count >= 28 else {
            throw FlowSyncBleFramingError.decryptionFailed
        }
        let nonceBytes = payload.prefix(12)
        guard nonceBytes.first == rxDirection else {
            throw FlowSyncBleFramingError.wrongDirection
        }
        let counter = readUInt64BE(nonceBytes, offset: 4)
        lock.lock()
        let lastAccepted = lastAcceptedRxCounter
        lock.unlock()
        guard counter > lastAccepted else {
            throw FlowSyncBleFramingError.replayDetected
        }

        let ciphertextStart = payload.index(payload.startIndex, offsetBy: 12)
        let tagStart = payload.index(payload.endIndex, offsetBy: -16)
        let ciphertext = payload[ciphertextStart..<tagStart]
        let tag = payload[tagStart..<payload.endIndex]

        let nonce = try AES.GCM.Nonce(data: nonceBytes)
        let sealedBox = try AES.GCM.SealedBox(nonce: nonce, ciphertext: ciphertext, tag: tag)
        let aad = Data([FlowSyncBleFraming.magicByte, flags])
        let plaintext = try AES.GCM.open(sealedBox, using: key, authenticating: aad)

        lock.lock()
        if counter > lastAcceptedRxCounter {
            lastAcceptedRxCounter = counter
        }
        lock.unlock()
        return plaintext
    }

    private func makeNonce(direction: UInt8, counter: UInt64) -> Data {
        var bytes = [UInt8](repeating: 0, count: 12)
        bytes[0] = direction
        var be = counter.bigEndian
        withUnsafeBytes(of: &be) { raw in
            for i in 0..<8 {
                bytes[4 + i] = raw[i]
            }
        }
        return Data(bytes)
    }

    private func readUInt64BE(_ data: Data, offset: Int) -> UInt64 {
        var value: UInt64 = 0
        let base = data.index(data.startIndex, offsetBy: offset)
        for i in 0..<8 {
            value = (value << 8) | UInt64(data[data.index(base, offsetBy: i)])
        }
        return value
    }
}

/// Cross-platform binary framing for FlowSync v2 BLE GATT (Raw DEFLATE RFC 1951 + AES-256-GCM + 8B BE chunking).
public enum FlowSyncBleFraming {
    public static let magicByte: UInt8 = 0xF2
    public static let headerSize: Int = 8
    public static let flagCompressed: UInt8 = 0x01
    public static let flagEncrypted: UInt8 = 0x02
    public static let flagHighPriority: UInt8 = 0x04
    public static let compressionThresholdBytes: Int = 160
    public static let maxAssembledBytes: Int = 512 * 1024
    public static let maxDecompressedBytes: Int = 1024 * 1024

    public static func attPayloadLimit(negotiatedMtu: Int) -> Int {
        max(20, min(negotiatedMtu - 3, 512))
    }

    public static func encode(
        envelopeData: Data,
        highPriority: Bool,
        msgSeq: UInt16,
        negotiatedMtu: Int,
        crypto: FlowSyncBleCrypto?
    ) throws -> [Data] {
        var body = envelopeData
        var flags: UInt8 = highPriority ? flagHighPriority : 0

        if envelopeData.count >= compressionThresholdBytes,
           let compressed = try? compressRawDeflate(envelopeData),
           compressed.count < envelopeData.count {
            body = compressed
            flags |= flagCompressed
        }

        if let crypto {
            flags |= flagEncrypted
            body = try crypto.encrypt(body, flags: flags)
        }

        guard body.count <= maxAssembledBytes else {
            throw FlowSyncBleFramingError.payloadTooLarge
        }

        let chunkDataMax = max(12, attPayloadLimit(negotiatedMtu: negotiatedMtu) - headerSize)
        let totalChunksInt = max(1, (body.count + chunkDataMax - 1) / chunkDataMax)
        guard totalChunksInt <= Int(UInt16.max) else {
            throw FlowSyncBleFramingError.tooManyChunks
        }

        let totalChunks = UInt16(totalChunksInt)
        var chunks: [Data] = []
        chunks.reserveCapacity(totalChunksInt)

        for chunkIndexInt in 0..<totalChunksInt {
            let startOffset = chunkIndexInt * chunkDataMax
            let endOffset = min(body.count, startOffset + chunkDataMax)
            let slice = body.subdata(in: startOffset..<endOffset)

            var frame = Data(capacity: headerSize + slice.count)
            frame.append(magicByte)
            frame.append(flags)
            appendUInt16BE(msgSeq, to: &frame)
            appendUInt16BE(UInt16(chunkIndexInt), to: &frame)
            appendUInt16BE(totalChunks, to: &frame)
            frame.append(slice)
            chunks.append(frame)
        }

        return chunks
    }

    public static func compressRawDeflate(_ data: Data) throws -> Data {
        if data.isEmpty { return Data() }
        return try processCompressionStream(data, operation: COMPRESSION_STREAM_ENCODE, maxOutputBytes: maxAssembledBytes + 4096)
    }

    public static func decompressRawDeflate(_ data: Data, maxOutputBytes: Int = maxDecompressedBytes) throws -> Data {
        if data.isEmpty { return Data() }
        return try processCompressionStream(data, operation: COMPRESSION_STREAM_DECODE, maxOutputBytes: maxOutputBytes)
    }

    private static func processCompressionStream(
        _ input: Data,
        operation: compression_stream_operation,
        maxOutputBytes: Int
    ) throws -> Data {
        let dummyDst = UnsafeMutablePointer<UInt8>.allocate(capacity: 1)
        let dummySrc = UnsafeMutablePointer<UInt8>.allocate(capacity: 1)
        defer {
            dummyDst.deallocate()
            dummySrc.deallocate()
        }

        var stream = compression_stream(
            dst_ptr: dummyDst,
            dst_size: 0,
            src_ptr: dummySrc,
            src_size: 0,
            state: nil
        )
        let initStatus = compression_stream_init(&stream, operation, COMPRESSION_ZLIB)
        guard initStatus != COMPRESSION_STATUS_ERROR else {
            throw operation == COMPRESSION_STREAM_ENCODE
                ? FlowSyncBleFramingError.compressionFailed
                : FlowSyncBleFramingError.decompressionFailed
        }
        defer { compression_stream_destroy(&stream) }

        let chunkSize = 4096
        let dstBuffer = UnsafeMutablePointer<UInt8>.allocate(capacity: chunkSize)
        defer { dstBuffer.deallocate() }

        var output = Data()
        let flags = Int32(COMPRESSION_STREAM_FINALIZE.rawValue)

        return try input.withUnsafeBytes { rawInput in
            guard let basePtr = rawInput.bindMemory(to: UInt8.self).baseAddress else {
                return Data()
            }
            stream.src_ptr = basePtr
            stream.src_size = rawInput.count

            while true {
                stream.dst_ptr = dstBuffer
                stream.dst_size = chunkSize
                let status = compression_stream_process(&stream, flags)
                let produced = chunkSize - stream.dst_size
                if produced > 0 {
                    if output.count + produced > maxOutputBytes {
                        throw FlowSyncBleFramingError.payloadTooLarge
                    }
                    output.append(dstBuffer, count: produced)
                }
                switch status {
                case COMPRESSION_STATUS_OK:
                    continue
                case COMPRESSION_STATUS_END:
                    return output
                default:
                    throw operation == COMPRESSION_STREAM_ENCODE
                        ? FlowSyncBleFramingError.compressionFailed
                        : FlowSyncBleFramingError.decompressionFailed
                }
            }
        }
    }

    private static func appendUInt16BE(_ value: UInt16, to data: inout Data) {
        data.append(UInt8((value >> 8) & 0xFF))
        data.append(UInt8(value & 0xFF))
    }
}

/// Reassembles fragmented FlowSync v2 BLE frames, enforcing concurrency, size, timeout, E2EE, and decompression limits.
public final class FlowSyncBleReassembler: @unchecked Sendable {
    public static let maxConcurrentMessages: Int = 8
    public static let messageTimeoutSeconds: TimeInterval = 10.0

    private struct PartialMessage {
        let flags: UInt8
        let totalChunks: Int
        let createdAt: TimeInterval
        var chunks: [Int: Data]
        var accumulatedBytes: Int
    }

    private var partialMessages: [UInt16: PartialMessage] = [:]
    private let lock = NSLock()

    public init() {}

    public func reset() {
        lock.lock()
        partialMessages.removeAll()
        lock.unlock()
    }

    public var activeBufferCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return partialMessages.count
    }

    public func feed(
        _ chunk: Data,
        now: TimeInterval = ProcessInfo.processInfo.systemUptime,
        crypto: FlowSyncBleCrypto?
    ) throws -> Data? {
        guard chunk.count >= FlowSyncBleFraming.headerSize else { return nil }
        guard chunk[chunk.startIndex] == FlowSyncBleFraming.magicByte else { return nil }

        let flags = chunk[chunk.index(chunk.startIndex, offsetBy: 1)]
        let msgSeq = readUInt16BE(chunk, offset: 2)
        let chunkIndex = Int(readUInt16BE(chunk, offset: 4))
        let totalChunks = Int(readUInt16BE(chunk, offset: 6))

        guard totalChunks > 0, chunkIndex < totalChunks else { return nil }

        let payloadStart = chunk.index(chunk.startIndex, offsetBy: FlowSyncBleFraming.headerSize)
        let slice = chunk[payloadStart..<chunk.endIndex]

        let completedPayload: Data? = lock.withLock {
            pruneExpiredLocked(now: now)

            if partialMessages[msgSeq] == nil {
                if partialMessages.count >= Self.maxConcurrentMessages {
                    if let oldestKey = partialMessages.min(by: { $0.value.createdAt < $1.value.createdAt })?.key {
                        partialMessages.removeValue(forKey: oldestKey)
                    }
                }
                partialMessages[msgSeq] = PartialMessage(
                    flags: flags,
                    totalChunks: totalChunks,
                    createdAt: now,
                    chunks: [:],
                    accumulatedBytes: 0
                )
            }

            guard var entry = partialMessages[msgSeq] else { return nil }
            guard entry.totalChunks == totalChunks, entry.flags == flags else {
                partialMessages.removeValue(forKey: msgSeq)
                return nil
            }
            if entry.chunks[chunkIndex] != nil {
                return nil
            }
            if entry.accumulatedBytes + slice.count > FlowSyncBleFraming.maxAssembledBytes {
                partialMessages.removeValue(forKey: msgSeq)
                return nil
            }

            entry.chunks[chunkIndex] = Data(slice)
            entry.accumulatedBytes += slice.count

            if entry.chunks.count < entry.totalChunks {
                partialMessages[msgSeq] = entry
                return nil
            }

            partialMessages.removeValue(forKey: msgSeq)
            var assembled = Data(capacity: entry.accumulatedBytes)
            for idx in 0..<entry.totalChunks {
                guard let part = entry.chunks[idx] else { return nil }
                assembled.append(part)
            }
            return assembled
        }

        guard var payload = completedPayload else { return nil }

        if (flags & FlowSyncBleFraming.flagEncrypted) != 0 {
            guard let crypto else {
                throw FlowSyncBleFramingError.decryptionFailed
            }
            payload = try crypto.decrypt(payload, flags: flags)
        }

        if (flags & FlowSyncBleFraming.flagCompressed) != 0 {
            payload = try FlowSyncBleFraming.decompressRawDeflate(
                payload,
                maxOutputBytes: FlowSyncBleFraming.maxDecompressedBytes
            )
        }

        return payload
    }

    private func pruneExpiredLocked(now: TimeInterval) {
        partialMessages = partialMessages.filter { _, entry in
            (now - entry.createdAt) <= Self.messageTimeoutSeconds
        }
    }

    private func readUInt16BE(_ data: Data, offset: Int) -> UInt16 {
        let b0 = UInt16(data[data.index(data.startIndex, offsetBy: offset)])
        let b1 = UInt16(data[data.index(data.startIndex, offsetBy: offset + 1)])
        return (b0 << 8) | b1
    }
}
