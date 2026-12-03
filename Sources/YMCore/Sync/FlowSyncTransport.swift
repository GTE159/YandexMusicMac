import Foundation

/// Transport connection lifecycle state for FlowSync v1 (LAN WebSocket) and future v2 transports (BLE GATT, Ynison).
public enum FlowSyncTransportState: Sendable, Equatable {
    case stopped
    case starting
    case listening(port: UInt16)
    case connected(peerId: String, peerName: String)
    case failed(String)
}

/// Operational status of the macOS BLE GATT server (`FlowSyncBleServer`).
public enum FlowSyncBleServerStatus: Sendable, Equatable {
    case stopped
    case starting
    case advertising
    case connected
    case bluetoothOff
    case unauthorized
    case failed(String)
}

/// Asynchronous events emitted by any `FlowSyncTransport` implementation.
public enum FlowSyncTransportEvent: Sendable {
    case stateChanged(FlowSyncTransportState)
    case activeChannelChanged(peerId: String, channel: FlowSyncChannelKind)
    case bleStatusChanged(FlowSyncBleServerStatus)
    case peerConnected(peerId: String, peerName: String, capabilities: FlowSyncCapabilities?)
    case peerDisconnected(peerId: String?, reason: String?)
    case messageReceived(peerId: String, envelope: FlowSyncEnvelope)
    case rttUpdated(peerId: String, rttMs: Double)
    case pairingAttemptFailed(reason: String)
    case authenticationRejected(code: UInt16, reason: String)
    case l2capAssetReceived(peerId: String, meta: L2capAssetMeta, data: Data)
    case l2capAssetFailed(peerId: String, requestId: String, reason: String)
}

public enum FlowSyncTransportError: Error, LocalizedError, Sendable, Equatable {
    case notRunning
    case peerNotConnected(String?)
    case encodingFailed
    case invalidState(String)

    public var errorDescription: String? {
        switch self {
        case .notRunning:
            return "FlowSync transport is not running."
        case .peerNotConnected(let peerId):
            return "FlowSync peer is not connected\(peerId.map { " (\($0))" } ?? "")."
        case .encodingFailed:
            return "Failed to encode FlowSync message."
        case .invalidState(let reason):
            return "Invalid FlowSync transport state: \(reason)"
        }
    }
}

/// Extensible transport abstraction for FlowSync v1 (Wi-Fi LAN WebSocket) and v2 (BLE GATT / Ynison).
public protocol FlowSyncTransport: Sendable {
    var events: AsyncStream<FlowSyncTransportEvent> { get }
    func start() async throws
    func stop() async
    func send(_ envelope: FlowSyncEnvelope, to peerId: String?) async throws
    func disconnectPeer(_ peerId: String, code: UInt16, reason: String?) async
}
