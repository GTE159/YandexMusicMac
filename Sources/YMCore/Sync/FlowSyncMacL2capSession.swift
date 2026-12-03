import Foundation
import CoreBluetooth

/// Dedicated RunLoop-backed BLE L2CAP CoC session on macOS.
/// CoreBluetooth `CBL2CAPChannel.inputStream` / `outputStream` require an active `RunLoop`
/// for `StreamDelegate` callbacks. This session runs a lightweight `Thread` + `RunLoop`
/// that auto-closes after 15 seconds of inactivity or immediately on Handoff/disconnect.
public final class FlowSyncMacL2capSession: NSObject, StreamDelegate, @unchecked Sendable {
    public let channel: CBL2CAPChannel
    public private(set) var peerId: String?

    private var thread: Thread?
    private var runLoop: CFRunLoop?
    private var idleTimer: Timer?
    private var helloTimeoutTimer: Timer?

    private let streamParser = FlowSyncL2capStreamParser()
    private var crypto: FlowSyncL2capCrypto?
    private var txQueue: [Data] = []
    private var txOffset: Int = 0
    private var isClosed: Bool = false
    private let stateLock = NSLock()

    private let idleTimeoutSeconds: TimeInterval = 15.0
    private let helloTimeoutSeconds: TimeInterval = 3.0

    private let helloValidator: @Sendable (UInt8, UInt8, Data) -> (peerId: String, crypto: FlowSyncL2capCrypto)?
    private let onAuthenticated: @Sendable (String, FlowSyncMacL2capSession) -> Void
    private let onAssetReceived: @Sendable (String, L2capAssetMeta, Data) -> Void
    private let onAssetError: @Sendable (String, String, String) -> Void
    private let onClosed: @Sendable (FlowSyncMacL2capSession, String) -> Void

    public init(
        channel: CBL2CAPChannel,
        helloValidator: @escaping @Sendable (UInt8, UInt8, Data) -> (peerId: String, crypto: FlowSyncL2capCrypto)?,
        onAuthenticated: @escaping @Sendable (String, FlowSyncMacL2capSession) -> Void,
        onAssetReceived: @escaping @Sendable (String, L2capAssetMeta, Data) -> Void,
        onAssetError: @escaping @Sendable (String, String, String) -> Void,
        onClosed: @escaping @Sendable (FlowSyncMacL2capSession, String) -> Void
    ) {
        self.channel = channel
        self.helloValidator = helloValidator
        self.onAuthenticated = onAuthenticated
        self.onAssetReceived = onAssetReceived
        self.onAssetError = onAssetError
        self.onClosed = onClosed
        super.init()
    }

    public func start() {
        stateLock.lock()
        guard !isClosed, thread == nil else {
            stateLock.unlock()
            return
        }
        let t = Thread { [weak self] in
            self?.runLoopMain()
        }
        t.name = "FlowSync.MacL2cap.\(channel.psm)"
        t.qualityOfService = .utility
        self.thread = t
        stateLock.unlock()
        t.start()
    }

    public func sendAsset(meta: L2capAssetMeta, rawBytes: Data) -> Bool {
        stateLock.lock()
        guard !isClosed, let crypto, let rl = runLoop else {
            stateLock.unlock()
            return false
        }
        stateLock.unlock()

        guard let frame = try? FlowSyncL2capFraming.encodeAssetData(meta: meta, rawBytes: rawBytes, crypto: crypto) else {
            return false
        }

        CFRunLoopPerformBlock(rl, CFRunLoopMode.defaultMode.rawValue) { [weak self] in
            guard let self, !self.isClosed else { return }
            self.txQueue.append(frame)
            self.resetIdleTimerOnRunLoop()
            self.drainOutputOnRunLoop()
        }
        CFRunLoopWakeUp(rl)
        return true
    }

    public func close(reason: String = "CLOSED") {
        stateLock.lock()
        if isClosed {
            stateLock.unlock()
            return
        }
        isClosed = true
        let rl = runLoop
        stateLock.unlock()

        if let rl {
            CFRunLoopPerformBlock(rl, CFRunLoopMode.defaultMode.rawValue) { [weak self] in
                self?.teardownOnRunLoop(reason: reason)
            }
            CFRunLoopWakeUp(rl)
        } else {
            onClosed(self, reason)
        }
    }

    // MARK: - RunLoop Thread

    private func runLoopMain() {
        let currentCFRunLoop = CFRunLoopGetCurrent()
        let currentRunLoop = RunLoop.current

        stateLock.lock()
        if isClosed {
            stateLock.unlock()
            onClosed(self, "CLOSED_BEFORE_START")
            return
        }
        self.runLoop = currentCFRunLoop
        stateLock.unlock()

        if let input = channel.inputStream {
            input.delegate = self
            input.schedule(in: currentRunLoop, forMode: .default)
            input.open()
        }
        if let output = channel.outputStream {
            output.delegate = self
            output.schedule(in: currentRunLoop, forMode: .default)
            output.open()
        }

        helloTimeoutTimer = Timer.scheduledTimer(withTimeInterval: helloTimeoutSeconds, repeats: false) { [weak self] _ in
            guard let self else { return }
            if self.crypto == nil {
                self.teardownOnRunLoop(reason: "HELLO_TIMEOUT")
            }
        }
        resetIdleTimerOnRunLoop()

        CFRunLoopRun()
    }

    private func resetIdleTimerOnRunLoop() {
        idleTimer?.invalidate()
        idleTimer = Timer.scheduledTimer(withTimeInterval: idleTimeoutSeconds, repeats: false) { [weak self] _ in
            self?.teardownOnRunLoop(reason: "IDLE_TIMEOUT")
        }
    }

    private func teardownOnRunLoop(reason: String) {
        stateLock.lock()
        isClosed = true
        stateLock.unlock()

        helloTimeoutTimer?.invalidate()
        helloTimeoutTimer = nil
        idleTimer?.invalidate()
        idleTimer = nil

        if let input = channel.inputStream {
            input.delegate = nil
            input.remove(from: .current, forMode: .default)
            input.close()
        }
        if let output = channel.outputStream {
            output.delegate = nil
            output.remove(from: .current, forMode: .default)
            output.close()
        }
        txQueue.removeAll()
        streamParser.reset()

        if let rl = runLoop {
            CFRunLoopStop(rl)
            runLoop = nil
        }
        onClosed(self, reason)
    }

    // MARK: - StreamDelegate

    public func stream(_ aStream: Stream, handle eventCode: Stream.Event) {
        switch eventCode {
        case .hasBytesAvailable:
            readAvailableOnRunLoop()
        case .hasSpaceAvailable:
            drainOutputOnRunLoop()
        case .errorOccurred:
            teardownOnRunLoop(reason: aStream.streamError?.localizedDescription ?? "L2CAP_STREAM_ERROR")
        case .endEncountered:
            teardownOnRunLoop(reason: "L2CAP_EOF")
        default:
            break
        }
    }

    private func readAvailableOnRunLoop() {
        guard let input = channel.inputStream else { return }
        var temp = [UInt8](repeating: 0, count: 8192)
        while input.hasBytesAvailable {
            let readCount = input.read(&temp, maxLength: temp.count)
            if readCount > 0 {
                resetIdleTimerOnRunLoop()
                streamParser.append(Data(temp[0..<readCount]))
                processFramesOnRunLoop()
            } else {
                break
            }
        }
    }

    private func processFramesOnRunLoop() {
        do {
            while let (frameType, flags, body) = try streamParser.nextFrameHeaderAndBody() {
                if crypto == nil {
                    guard frameType == FlowSyncL2capFrameType.hello.rawValue,
                          let result = helloValidator(frameType, flags, body) else {
                        teardownOnRunLoop(reason: "L2CAP_HELLO_REJECTED")
                        return
                    }
                    self.peerId = result.peerId
                    self.crypto = result.crypto
                    helloTimeoutTimer?.invalidate()
                    helloTimeoutTimer = nil
                    onAuthenticated(result.peerId, self)
                    continue
                }

                guard let crypto, let peerId else {
                    teardownOnRunLoop(reason: "L2CAP_UNAUTHENTICATED")
                    return
                }
                let decoded = try FlowSyncL2capFraming.decodeFrame(
                    frameTypeRaw: frameType,
                    flags: flags,
                    encryptedBody: body,
                    crypto: crypto
                )
                switch decoded {
                case .hello:
                    break
                case .assetData(let meta, let data):
                    onAssetReceived(peerId, meta, data)
                case .assetError(let err):
                    onAssetError(peerId, err.requestId, err.reason)
                case .close(let reason):
                    teardownOnRunLoop(reason: reason ?? "PEER_CLOSED")
                    return
                }
            }
        } catch {
            teardownOnRunLoop(reason: "L2CAP_FRAMING_ERROR")
        }
    }

    private func drainOutputOnRunLoop() {
        guard let output = channel.outputStream else { return }
        while output.hasSpaceAvailable, let first = txQueue.first {
            let remaining = first.count - txOffset
            if remaining <= 0 {
                txQueue.removeFirst()
                txOffset = 0
                continue
            }
            let written = first.withUnsafeBytes { rawBuf -> Int in
                guard let base = rawBuf.bindMemory(to: UInt8.self).baseAddress else { return -1 }
                return output.write(base.advanced(by: txOffset), maxLength: remaining)
            }
            if written > 0 {
                resetIdleTimerOnRunLoop()
                txOffset += written
                if txOffset >= first.count {
                    txQueue.removeFirst()
                    txOffset = 0
                }
            } else {
                break
            }
        }
    }
}
