import Foundation
import CryptoKit
import Security
import Darwin

public struct PairedPeerRecord: Codable, Sendable, Equatable, Identifiable {
    public var id: String { peerDeviceId }
    public let peerDeviceId: String
    public let peerName: String
    public let sharedSecret: String
    public let peerMacAddress: String?
    public let pairedAtMs: Int64

    public init(
        peerDeviceId: String,
        peerName: String,
        sharedSecret: String,
        peerMacAddress: String? = nil,
        pairedAtMs: Int64 = Int64(Date().timeIntervalSince1970 * 1000)
    ) {
        self.peerDeviceId = peerDeviceId
        self.peerName = peerName
        self.sharedSecret = sharedSecret
        self.peerMacAddress = peerMacAddress
        self.pairedAtMs = pairedAtMs
    }
}

public struct PairingSession: Sendable, Equatable {
    public let pin: String
    public let createdAt: Date
    public let expiresAt: Date
    public let remainingAttempts: Int

    public init(pin: String, createdAt: Date, expiresAt: Date, remainingAttempts: Int = 5) {
        self.pin = pin
        self.createdAt = createdAt
        self.expiresAt = expiresAt
        self.remainingAttempts = remainingAttempts
    }

    public func isExpired(at date: Date = Date()) -> Bool {
        date >= expiresAt
    }
}

public enum PairingVerificationResult: Sendable, Equatable {
    case accepted(confirm: PairConfirmPayload, peer: PairedPeerRecord)
    case rejected(confirm: PairConfirmPayload, closeCode: UInt16)
}

public enum AuthVerificationResult: Sendable, Equatable {
    case authenticated(peer: PairedPeerRecord)
    case rejected(closeCode: UInt16, reason: String)
}

/// Manages FlowSync cryptographic primitives, PIN pairing window, HMAC-SHA256 verification,
/// and Keychain vault persistence of paired devices.
public actor FlowSyncSecurity {
    public static let shared = FlowSyncSecurity()

    private static let localDeviceIdKeychainAccount = "flowsync_local_device_id"
    private static let pairedPeersKeychainAccount = "flowsync_paired_peers"
    private static let maxPairingAttempts = 5

    private let keychain: KeychainManager
    private var cachedDeviceId: String?
    private var currentPairingSession: PairingSession?

    public init(keychain: KeychainManager = .shared) {
        self.keychain = keychain
    }

    // MARK: - Pure Cryptographic Helpers

    /// Returns the first 12 lowercase hex characters of `SHA256(ownerUid)`.
    /// Returns an empty string if `ownerUid` is empty after trimming.
    public static func computeUidHash(ownerUid: String) -> String {
        let trimmed = ownerUid.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        let digest = SHA256.hash(data: Data(trimmed.utf8))
        let hex = digest.map { String(format: "%02x", $0) }.joined()
        return String(hex.prefix(12))
    }

    /// Generates a cryptographically random 256-bit (32-byte) secret encoded as Base64.
    public static func generateSharedSecret() -> String {
        randomBytes(count: 32).base64EncodedString()
    }

    /// Generates a cryptographically random 128-bit (16-byte) challenge nonce encoded as Base64.
    public static func generateNonce() -> String {
        randomBytes(count: 16).base64EncodedString()
    }

    /// Generates a uniform 6-digit numeric PIN (`000000`...`999999`) using rejection sampling.
    public static func generateNumericPIN() -> String {
        let upperBound: UInt32 = 1_000_000
        let limit = UInt32.max - (UInt32.max % upperBound)
        while true {
            var value: UInt32 = 0
            let status = withUnsafeMutableBytes(of: &value) { buffer in
                SecRandomCopyBytes(kSecRandomDefault, buffer.count, buffer.baseAddress!)
            }
            if status != errSecSuccess {
                return String(format: "%06d", Int.random(in: 0..<1_000_000))
            }
            if value < limit {
                return String(format: "%06u", value % upperBound)
            }
        }
    }

    /// Computes `Base64(HMAC_SHA256(key: Base64Decode(sharedSecret), data: UTF8(nonce + deviceId + uidHash)))`.
    public static func computeAuthHMAC(
        sharedSecretBase64: String,
        nonce: String,
        deviceId: String,
        uidHash: String
    ) -> String? {
        guard let secretData = Data(base64Encoded: sharedSecretBase64), !secretData.isEmpty else {
            return nil
        }
        let message = nonce + deviceId + uidHash
        let key = SymmetricKey(data: secretData)
        let mac = HMAC<SHA256>.authenticationCode(for: Data(message.utf8), using: key)
        return Data(mac).base64EncodedString()
    }

    /// Verifies `candidateHMACBase64` in constant time using CryptoKit.
    public static func verifyAuthHMAC(
        sharedSecretBase64: String,
        nonce: String,
        deviceId: String,
        uidHash: String,
        candidateHMACBase64: String
    ) -> Bool {
        guard
            let secretData = Data(base64Encoded: sharedSecretBase64),
            !secretData.isEmpty,
            let candidateData = Data(base64Encoded: candidateHMACBase64),
            !candidateData.isEmpty
        else {
            return false
        }
        let message = nonce + deviceId + uidHash
        let key = SymmetricKey(data: secretData)
        return HMAC<SHA256>.isValidAuthenticationCode(
            candidateData,
            authenticating: Data(message.utf8),
            using: key
        )
    }

    /// Constant-time UTF-8 string comparison for PIN checks.
    public static func constantTimeEquals(_ lhs: String, _ rhs: String) -> Bool {
        let lhsBytes = Array(lhs.utf8)
        let rhsBytes = Array(rhs.utf8)
        guard lhsBytes.count == rhsBytes.count else { return false }
        var diff: UInt8 = 0
        for index in lhsBytes.indices {
            diff |= lhsBytes[index] ^ rhsBytes[index]
        }
        return diff == 0
    }

    /// Returns the primary Ethernet/Wi-Fi MAC address (e.g. `AA:BB:CC:DD:EE:FF`) for Wake-on-LAN advertisement.
    public static func localMacAddress() -> String? {
        var ifaddrPointer: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddrPointer) == 0, let firstAddr = ifaddrPointer else {
            return nil
        }
        defer { freeifaddrs(ifaddrPointer) }

        var candidates: [(name: String, mac: String)] = []
        var cursor: UnsafeMutablePointer<ifaddrs>? = firstAddr

        while let ptr = cursor {
            defer { cursor = ptr.pointee.ifa_next }
            let interface = ptr.pointee
            guard let addr = interface.ifa_addr, addr.pointee.sa_family == UInt8(AF_LINK) else {
                continue
            }

            let name = String(cString: interface.ifa_name)
            guard name.hasPrefix("en") else { continue }

            let sdl = addr.withMemoryRebound(to: sockaddr_dl.self, capacity: 1) { $0.pointee }
            let addressLength = Int(sdl.sdl_alen)
            guard addressLength == 6 else { continue }

            let nameLength = Int(sdl.sdl_nlen)
            let bytes: [UInt8] = withUnsafePointer(to: &addr.pointee) { saPtr in
                saPtr.withMemoryRebound(to: UInt8.self, capacity: Int(addr.pointee.sa_len)) { rawPtr in
                    let dataOffset = MemoryLayout<sockaddr_dl>.offset(of: \sockaddr_dl.sdl_data) ?? 8
                    let macStart = dataOffset + nameLength
                    return (0..<6).map { rawPtr[macStart + $0] }
                }
            }

            guard bytes.contains(where: { $0 != 0 }) else { continue }
            let formatted = bytes.map { String(format: "%02X", $0) }.joined(separator: ":")
            candidates.append((name: name, mac: formatted))
        }

        if let en0 = candidates.first(where: { $0.name == "en0" }) {
            return en0.mac
        }
        return candidates.first?.mac
    }

    private static func randomBytes(count: Int) -> Data {
        var bytes = [UInt8](repeating: 0, count: count)
        let status = SecRandomCopyBytes(kSecRandomDefault, count, &bytes)
        if status != errSecSuccess {
            for index in bytes.indices {
                bytes[index] = UInt8.random(in: 0...255)
            }
        }
        return Data(bytes)
    }

    // MARK: - Device Identity & Keychain Peer Store

    /// Returns a stable device UUID persisted in Keychain.
    public func localDeviceId() -> String {
        if let cachedDeviceId {
            return cachedDeviceId
        }
        if let stored = try? keychain.getRawString(forAccount: Self.localDeviceIdKeychainAccount),
           !stored.isEmpty {
            cachedDeviceId = stored
            return stored
        }
        let generated = UUID().uuidString.lowercased()
        try? keychain.setRawString(generated, forAccount: Self.localDeviceIdKeychainAccount)
        cachedDeviceId = generated
        return generated
    }

    public func pairedPeers() -> [PairedPeerRecord] {
        (try? keychain.getCodable([PairedPeerRecord].self, forAccount: Self.pairedPeersKeychainAccount)) ?? []
    }

    public func peer(for deviceId: String) -> PairedPeerRecord? {
        pairedPeers().first { $0.peerDeviceId == deviceId }
    }

    public func savePeer(_ peer: PairedPeerRecord) throws {
        var peers = pairedPeers()
        peers.removeAll { $0.peerDeviceId == peer.peerDeviceId }
        peers.append(peer)
        try keychain.setCodable(peers, forAccount: Self.pairedPeersKeychainAccount)
    }

    public func removePeer(deviceId: String) throws {
        var peers = pairedPeers()
        peers.removeAll { $0.peerDeviceId == deviceId }
        if peers.isEmpty {
            try keychain.deleteAccount(Self.pairedPeersKeychainAccount)
        } else {
            try keychain.setCodable(peers, forAccount: Self.pairedPeersKeychainAccount)
        }
    }

    public func clearAllPeers() throws {
        try keychain.deleteAccount(Self.pairedPeersKeychainAccount)
    }

    // MARK: - Pairing Window & Challenge-Response Verification

    @discardableResult
    public func startPairingWindow(
        ttlSeconds: TimeInterval = FlowSyncConstants.pinTTLSeconds,
        now: Date = Date()
    ) -> PairingSession {
        let session = PairingSession(
            pin: Self.generateNumericPIN(),
            createdAt: now,
            expiresAt: now.addingTimeInterval(ttlSeconds),
            remainingAttempts: Self.maxPairingAttempts
        )
        currentPairingSession = session
        return session
    }

    public func cancelPairingWindow() {
        currentPairingSession = nil
    }

    public func activePairingSession(now: Date = Date()) -> PairingSession? {
        guard let session = currentPairingSession else { return nil }
        if session.isExpired(at: now) || session.remainingAttempts <= 0 {
            currentPairingSession = nil
            return nil
        }
        return session
    }

    /// Validates an incoming `pair_request` against the active pairing window and `uidHash`.
    /// On success, generates a 256-bit `sharedSecret`, saves the peer to Keychain, and closes the PIN window.
    public func processPairingRequest(
        _ request: PairRequestPayload,
        expectedUidHash: String,
        serverName: String,
        serverMacAddress: String?,
        now: Date = Date()
    ) -> PairingVerificationResult {
        guard !expectedUidHash.isEmpty, Self.constantTimeEquals(request.uidHash.lowercased(), expectedUidHash.lowercased()) else {
            return .rejected(
                confirm: PairConfirmPayload(accepted: false, reason: "ACCOUNT_MISMATCH"),
                closeCode: FlowSyncConstants.closeCodeAccountMismatch
            )
        }

        guard let session = activePairingSession(now: now) else {
            return .rejected(
                confirm: PairConfirmPayload(accepted: false, reason: "INVALID_OR_EXPIRED_PIN"),
                closeCode: FlowSyncConstants.closeCodeUnauthorized
            )
        }

        let trimmedPin = request.pin.trimmingCharacters(in: .whitespacesAndNewlines)
        guard Self.constantTimeEquals(trimmedPin, session.pin) else {
            let nextAttempts = session.remainingAttempts - 1
            if nextAttempts <= 0 {
                currentPairingSession = nil
            } else {
                currentPairingSession = PairingSession(
                    pin: session.pin,
                    createdAt: session.createdAt,
                    expiresAt: session.expiresAt,
                    remainingAttempts: nextAttempts
                )
            }
            return .rejected(
                confirm: PairConfirmPayload(accepted: false, reason: "INVALID_OR_EXPIRED_PIN"),
                closeCode: FlowSyncConstants.closeCodeUnauthorized
            )
        }

        // Valid PIN and matching account: consume window and persist peer.
        currentPairingSession = nil
        let secret = Self.generateSharedSecret()
        let peer = PairedPeerRecord(
            peerDeviceId: request.deviceId,
            peerName: request.deviceName,
            sharedSecret: secret,
            peerMacAddress: request.macAddress,
            pairedAtMs: Int64(now.timeIntervalSince1970 * 1000)
        )

        do {
            try savePeer(peer)
        } catch {
            return .rejected(
                confirm: PairConfirmPayload(accepted: false, reason: "KEYCHAIN_ERROR"),
                closeCode: FlowSyncConstants.closeCodeUnauthorized
            )
        }

        let confirm = PairConfirmPayload(
            accepted: true,
            serverDeviceId: localDeviceId(),
            serverName: serverName,
            serverMacAddress: serverMacAddress,
            sharedSecret: secret,
            reason: nil
        )
        return .accepted(confirm: confirm, peer: peer)
    }

    /// Verifies `auth_response` using `uidHash` equality and constant-time HMAC-SHA256 over `nonce + deviceId + uidHash`.
    public func verifyAuthResponse(
        _ response: AuthResponsePayload,
        nonce: String,
        expectedUidHash: String
    ) -> AuthVerificationResult {
        guard !expectedUidHash.isEmpty,
              Self.constantTimeEquals(response.uidHash.lowercased(), expectedUidHash.lowercased()) else {
            return .rejected(closeCode: FlowSyncConstants.closeCodeAccountMismatch, reason: "ACCOUNT_MISMATCH")
        }

        guard let peer = peer(for: response.deviceId) else {
            return .rejected(closeCode: FlowSyncConstants.closeCodeUnauthorized, reason: "UNKNOWN_PEER")
        }

        let isValid = Self.verifyAuthHMAC(
            sharedSecretBase64: peer.sharedSecret,
            nonce: nonce,
            deviceId: response.deviceId,
            uidHash: response.uidHash,
            candidateHMACBase64: response.hmac
        )
        guard isValid else {
            return .rejected(closeCode: FlowSyncConstants.closeCodeUnauthorized, reason: "INVALID_HMAC")
        }

        return .authenticated(peer: peer)
    }
}
