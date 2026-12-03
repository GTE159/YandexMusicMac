import Foundation
import Darwin
import IOBluetooth
import CoreBluetooth

/// Snapshot of a paired macOS Bluetooth device mapped to `Sendable` primitives for concurrency safety.
public struct BluetoothDeviceSnapshot: Sendable, Equatable, Identifiable {
    public var id: String { address }
    public let address: String
    public let name: String
    public let isConnected: Bool
    public let deviceClassMajor: UInt32
    public let deviceClassMinor: UInt32
    public let serviceClassMajor: UInt32

    public init(
        address: String,
        name: String,
        isConnected: Bool,
        deviceClassMajor: UInt32,
        deviceClassMinor: UInt32 = 0,
        serviceClassMajor: UInt32 = 0
    ) {
        self.address = MacBluetoothHandoffController.normalizeMacAddress(address)
        self.name = name
        self.isConnected = isConnected
        self.deviceClassMajor = deviceClassMajor
        self.deviceClassMinor = deviceClassMinor
        self.serviceClassMajor = serviceClassMajor
    }

    /// True for HID peripherals (mice, keyboards, trackpads, gamepads). Must NEVER be disconnected.
    public var isHIDDevice: Bool {
        deviceClassMajor == UInt32(kBluetoothDeviceClassMajorPeripheral)
    }

    /// True for audio sink/headset/speaker devices (excluding HID peripherals).
    public var isAudioDevice: Bool {
        guard !isHIDDevice else { return false }
        if deviceClassMajor == UInt32(kBluetoothDeviceClassMajorAudio) {
            return true
        }
        let audioServiceMask = UInt32(kBluetoothServiceClassMajorAudio)
        let renderingServiceMask = UInt32(kBluetoothServiceClassMajorRendering)
        return (serviceClassMajor & (audioServiceMask | renderingServiceMask)) != 0
    }
}

/// Timing configuration for Bluetooth handoff operations (Clean BT Handoff protocol).
public struct BluetoothHandoffTiming: Sendable, Equatable {
    public let powerReadyTimeoutMs: Int
    public let powerPollIntervalMs: Int
    public let connectTimeoutMs: Int
    public let retryDelayMs: Int
    public let routingStabilizationMs: Int
    public let disconnectTimeoutMs: Int
    public let rfGuardCooldownMs: Int
    public let audioRouteWaitTimeoutMs: Int
    public let idlePowerOffDelayMs: Int

    public init(
        powerReadyTimeoutMs: Int = 3500,
        powerPollIntervalMs: Int = 100,
        connectTimeoutMs: Int = 5000,
        retryDelayMs: Int = 1500,
        routingStabilizationMs: Int = 350,
        disconnectTimeoutMs: Int = 3000,
        rfGuardCooldownMs: Int = 800,
        audioRouteWaitTimeoutMs: Int = 3000,
        idlePowerOffDelayMs: Int = 50_000
    ) {
        self.powerReadyTimeoutMs = powerReadyTimeoutMs
        self.powerPollIntervalMs = powerPollIntervalMs
        self.connectTimeoutMs = connectTimeoutMs
        self.retryDelayMs = retryDelayMs
        self.routingStabilizationMs = routingStabilizationMs
        self.disconnectTimeoutMs = disconnectTimeoutMs
        self.rfGuardCooldownMs = rfGuardCooldownMs
        self.audioRouteWaitTimeoutMs = audioRouteWaitTimeoutMs
        self.idlePowerOffDelayMs = idlePowerOffDelayMs
    }

    public static let specDefault = BluetoothHandoffTiming()
}

/// Structured result of releasing Bluetooth headphones on macOS.
public struct BluetoothReleaseResult: Sendable, Equatable {
    public let aclDisconnected: Bool
    public let powerTurnedOff: Bool

    public init(aclDisconnected: Bool, powerTurnedOff: Bool = false) {
        self.aclDisconnected = aclDisconnected
        self.powerTurnedOff = powerTurnedOff
    }
}

/// Outcome of preparing Bluetooth headphones for incoming handoff to Mac.
public enum BluetoothHandoffResult: Sendable, Equatable {
    case connected
    case skipped(reason: String)
    case failed(reason: HandoffAbortReason, message: String)

    public var isSuccess: Bool {
        switch self {
        case .connected, .skipped:
            return true
        case .failed:
            return false
        }
    }
}

/// Abstract backend for IOBluetooth operations to allow deterministic unit testing without hardware.
public protocol BluetoothSystemBackend: Sendable {
    var canTogglePower: Bool { get }
    func isAuthorizationDenied() -> Bool
    func ensureAuthorizationInitialized() async
    func isPowerOn() -> Bool
    func setPower(enabled: Bool) -> Bool
    func pairedDevices() -> [BluetoothDeviceSnapshot]
    func openConnection(address: String) async -> Bool
    func closeConnection(address: String) async -> Bool
}

public extension BluetoothSystemBackend {
    func isAuthorizationDenied() -> Bool { false }
    func ensureAuthorizationInitialized() async {}
}

private final class CoreBluetoothAuthHelper: NSObject, CBCentralManagerDelegate, @unchecked Sendable {
    static let shared = CoreBluetoothAuthHelper()
    private var manager: CBCentralManager?
    private let lock = NSLock()

    func warmUpIfNeeded() {
        guard Bundle.main.object(forInfoDictionaryKey: "NSBluetoothAlwaysUsageDescription") != nil else {
            return
        }
        lock.withLock {
            if manager == nil {
                manager = CBCentralManager(delegate: self, queue: nil, options: [CBCentralManagerOptionShowPowerAlertKey: false])
            }
        }
    }

    func centralManagerDidUpdateState(_ central: CBCentralManager) {}
}

/// Live IOBluetooth implementation using dynamic `dlopen`/`dlsym` for private power state preference symbols.
public final class LiveIOBluetoothBackend: BluetoothSystemBackend, @unchecked Sendable {
    private typealias GetPowerStateFn = @convention(c) () -> Int32
    private typealias SetPowerStateFn = @convention(c) (Int32) -> Void

    public static let frameworkPath = "/System/Library/Frameworks/IOBluetooth.framework/IOBluetooth"

    private let getPowerStateFn: GetPowerStateFn?
    private let setPowerStateFn: SetPowerStateFn?
    private let btQueue = DispatchQueue(label: "com.flow.yandexmusic.iobluetooth", qos: .userInitiated)

    public init(frameworkPath: String = LiveIOBluetoothBackend.frameworkPath) {
        if let handle = dlopen(frameworkPath, RTLD_LAZY),
           let getSym = dlsym(handle, "IOBluetoothPreferenceGetControllerPowerState"),
           let setSym = dlsym(handle, "IOBluetoothPreferenceSetControllerPowerState") {
            self.getPowerStateFn = unsafeBitCast(getSym, to: GetPowerStateFn.self)
            self.setPowerStateFn = unsafeBitCast(setSym, to: SetPowerStateFn.self)
        } else {
            self.getPowerStateFn = nil
            self.setPowerStateFn = nil
        }
    }

    public var canTogglePower: Bool {
        getPowerStateFn != nil && setPowerStateFn != nil
    }

    public func isAuthorizationDenied() -> Bool {
        guard Bundle.main.object(forInfoDictionaryKey: "NSBluetoothAlwaysUsageDescription") != nil else {
            return false
        }
        let auth = CBManager.authorization
        return auth == .denied || auth == .restricted
    }

    public func ensureAuthorizationInitialized() async {
        guard Bundle.main.object(forInfoDictionaryKey: "NSBluetoothAlwaysUsageDescription") != nil else {
            return
        }
        CoreBluetoothAuthHelper.shared.warmUpIfNeeded()
        if CBManager.authorization == .notDetermined {
            try? await Task.sleep(for: .milliseconds(250))
        }
    }

    public func isPowerOn() -> Bool {
        if Bundle.main.object(forInfoDictionaryKey: "NSBluetoothAlwaysUsageDescription") != nil,
           let host = IOBluetoothHostController.default(),
           host.powerState == kBluetoothHCIPowerStateON {
            return true
        }
        if let getPowerStateFn {
            return getPowerStateFn() != 0
        }
        return false
    }

    public func setPower(enabled: Bool) -> Bool {
        guard Bundle.main.object(forInfoDictionaryKey: "NSBluetoothAlwaysUsageDescription") != nil,
              let setPowerStateFn else {
            return false
        }
        CoreBluetoothAuthHelper.shared.warmUpIfNeeded()
        setPowerStateFn(enabled ? 1 : 0)
        CFPreferencesAppSynchronize("com.apple.Bluetooth" as CFString)
        return true
    }

    public func pairedDevices() -> [BluetoothDeviceSnapshot] {
        guard Bundle.main.object(forInfoDictionaryKey: "NSBluetoothAlwaysUsageDescription") != nil,
              let rawDevices = IOBluetoothDevice.pairedDevices() as? [IOBluetoothDevice] else {
            return []
        }
        return rawDevices.compactMap { device in
            guard let address = device.addressString, !address.isEmpty else { return nil }
            let name = device.nameOrAddress ?? address
            return BluetoothDeviceSnapshot(
                address: address,
                name: name,
                isConnected: device.isConnected(),
                deviceClassMajor: UInt32(device.deviceClassMajor),
                deviceClassMinor: UInt32(device.deviceClassMinor),
                serviceClassMajor: UInt32(device.serviceClassMajor)
            )
        }
    }

    public func openConnection(address: String) async -> Bool {
        let normalized = MacBluetoothHandoffController.normalizeMacAddress(address)
        return await withCheckedContinuation { continuation in
            btQueue.async {
                guard let device = Self.findDevice(normalizedAddress: normalized) else {
                    continuation.resume(returning: false)
                    return
                }
                if device.isConnected() {
                    continuation.resume(returning: true)
                    return
                }
                let result = device.openConnection()
                continuation.resume(returning: result == kIOReturnSuccess || device.isConnected())
            }
        }
    }

    public func closeConnection(address: String) async -> Bool {
        let normalized = MacBluetoothHandoffController.normalizeMacAddress(address)
        return await withCheckedContinuation { continuation in
            btQueue.async {
                guard let device = Self.findDevice(normalizedAddress: normalized) else {
                    continuation.resume(returning: false)
                    return
                }
                // Strict HID safety guard: never disconnect non-audio / HID devices.
                let isHID = UInt32(device.deviceClassMajor) == UInt32(kBluetoothDeviceClassMajorPeripheral)
                guard !isHID else {
                    continuation.resume(returning: false)
                    return
                }
                if !device.isConnected() {
                    continuation.resume(returning: true)
                    return
                }
                let result = device.closeConnection()
                continuation.resume(returning: result == kIOReturnSuccess || !device.isConnected())
            }
        }
    }

    private static func findDevice(normalizedAddress: String) -> IOBluetoothDevice? {
        if let rawDevices = IOBluetoothDevice.pairedDevices() as? [IOBluetoothDevice] {
            if let matched = rawDevices.first(where: {
                guard let addr = $0.addressString else { return false }
                return MacBluetoothHandoffController.normalizeMacAddress(addr) == normalizedAddress
            }) {
                return matched
            }
        }
        let hyphenAddress = normalizedAddress.replacingOccurrences(of: ":", with: "-").lowercased()
        return IOBluetoothDevice(addressString: hyphenAddress) ?? IOBluetoothDevice(addressString: normalizedAddress)
    }
}

/// Manages smart Bluetooth headphone handoff on macOS with dynamic IOBluetooth loading
/// and strict 3-rule HID peripheral protection.
public actor MacBluetoothHandoffController {
    public static let shared = MacBluetoothHandoffController()

    private let backend: any BluetoothSystemBackend
    private let timing: BluetoothHandoffTiming
    private let audioRouteReadyCheck: (@Sendable (String?) async -> Bool)?
    private let audioRouteAbsentCheck: (@Sendable (String?) async -> Bool)?
    private var isBleSyncActiveProvider: (@Sendable () async -> Bool)?
    private var idlePowerOffTask: Task<Void, Never>?
    public private(set) var didFlowEnableBluetooth: Bool = false

    public func setBleSyncActiveProvider(_ provider: (@Sendable () async -> Bool)?) {
        self.isBleSyncActiveProvider = provider
    }

    public init(
        backend: any BluetoothSystemBackend = LiveIOBluetoothBackend(),
        timing: BluetoothHandoffTiming = .specDefault,
        audioRouteReadyCheck: (@Sendable (String?) async -> Bool)? = nil,
        audioRouteAbsentCheck: (@Sendable (String?) async -> Bool)? = nil
    ) {
        self.backend = backend
        self.timing = timing
        self.audioRouteReadyCheck = audioRouteReadyCheck
        self.audioRouteAbsentCheck = audioRouteAbsentCheck
    }

    private func logBt(_ phase: String, _ detail: String = "") {
        let ms = Int64(ProcessInfo.processInfo.systemUptime * 1000.0)
        if detail.isEmpty {
            print("[FlowSync-BT] [\(ms) ms] \(phase)")
        } else {
            print("[FlowSync-BT] [\(ms) ms] \(phase) | \(detail)")
        }
    }

    // MARK: - Capabilities & Device Discovery

    public var canToggleBluetoothPower: Bool {
        backend.canTogglePower
    }

    public func isBluetoothPowerOn() -> Bool {
        backend.isPowerOn()
    }

    public func pairedDevices() -> [BluetoothDeviceSnapshot] {
        backend.pairedDevices()
    }

    public func pairedAudioDevices() -> [BluetoothDeviceSnapshot] {
        backend.pairedDevices().filter(\.isAudioDevice)
    }

    public func connectedAudioDevice() -> BluetoothDeviceSnapshot? {
        backend.pairedDevices().first(where: { $0.isAudioDevice && $0.isConnected })
    }

    public static func normalizeMacAddress(_ address: String) -> String {
        address
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "-", with: ":")
            .uppercased()
    }

    // MARK: - 3-Rule HID Protection Policy

    /// Evaluates whether FlowSync is allowed to turn OFF macOS Bluetooth power.
    /// Returns `true` ONLY when ALL 3 conditions hold simultaneously:
    /// 1. `autoManageBluetooth == true`
    /// 2. `didFlowEnableBluetooth == true`
    /// 3. Among `pairedDevices`, there are NO other connected devices (especially HID mice/keyboards/trackpads).
    public static func shouldDisableBluetooth(
        autoManageBluetooth: Bool,
        didFlowEnableBluetooth: Bool,
        canToggleBluetoothPower: Bool,
        pairedDevices: [BluetoothDeviceSnapshot],
        excludingAudioAddress: String? = nil,
        hasActiveBleSyncSession: Bool = false
    ) -> Bool {
        guard !hasActiveBleSyncSession else { return false }
        guard autoManageBluetooth else { return false }
        guard didFlowEnableBluetooth else { return false }
        guard canToggleBluetoothPower else { return false }

        let normalizedExcluded = excludingAudioAddress.map(normalizeMacAddress)

        for device in pairedDevices where device.isConnected {
            // Rule 3a: Any connected HID device (mouse, keyboard, trackpad) ALWAYS blocks BT power-off.
            if device.isHIDDevice {
                return false
            }
            // Rule 3b: Any other connected device (not the single-point headphones just released) blocks BT power-off.
            if let normalizedExcluded, device.address == normalizedExcluded && device.isAudioDevice {
                continue
            }
            return false
        }

        return true
    }

    public func resolveTargetHeadphoneMac(
        macAddress: String?,
        headphoneName: String?
    ) -> String? {
        if let rawMac = macAddress?.trimmingCharacters(in: .whitespacesAndNewlines), !rawMac.isEmpty {
            return Self.normalizeMacAddress(rawMac)
        }
        let audioDevices = backend.pairedDevices().filter(\.isAudioDevice)
        if let rawName = headphoneName?.trimmingCharacters(in: .whitespacesAndNewlines), !rawName.isEmpty {
            if let exact = audioDevices.first(where: { $0.name.caseInsensitiveCompare(rawName) == .orderedSame }) {
                return exact.address
            }
            if let partial = audioDevices.first(where: { $0.name.localizedCaseInsensitiveContains(rawName) || rawName.localizedCaseInsensitiveContains($0.name) }) {
                return partial.address
            }
        }
        if audioDevices.count == 1 {
            return audioDevices[0].address
        }
        return nil
    }

    // MARK: - Incoming Handoff (Android -> Mac)

    /// Phase 1 (`handoff_prepare`): Ensures Mac Bluetooth controller is powered ON (waiting up to 2s).
    /// For `.singlePointAuto`, defers `openConnection()` until `handoff_commit` (after Android disconnects).
    /// For `.multipoint`, attempts `openConnection()` immediately.
    public func prepareBluetoothForIncomingHandoff(
        macAddress: String?,
        headphoneName: String?,
        mode: HeadphoneMode,
        autoManageBluetooth: Bool,
        timeoutMs: Int? = nil
    ) async -> BluetoothHandoffResult {
        guard mode != .speakersOnly else {
            return .skipped(reason: "speakersOnly mode")
        }

        if let powerFailure = await ensureBluetoothPowerOn(autoManageBluetooth: autoManageBluetooth) {
            return powerFailure
        }

        if mode == .multipoint {
            return await connectHeadphonesAfterRelease(
                macAddress: macAddress,
                headphoneName: headphoneName,
                mode: mode,
                autoManageBluetooth: autoManageBluetooth,
                timeoutMs: timeoutMs
            )
        }

        return .skipped(reason: "Deferred single-point connection until peer disconnects")
    }

    /// Phase 2 (`handoff_commit`): Connects headphones to Mac after peer has released the single-point link.
    public func connectHeadphonesAfterRelease(
        macAddress: String?,
        headphoneName: String?,
        mode: HeadphoneMode,
        autoManageBluetooth: Bool,
        timeoutMs: Int? = nil
    ) async -> BluetoothHandoffResult {
        guard mode != .speakersOnly else {
            return .skipped(reason: "speakersOnly mode")
        }

        guard let targetMac = resolveTargetHeadphoneMac(macAddress: macAddress, headphoneName: headphoneName) else {
            return .skipped(reason: "No headphone MAC resolved")
        }

        return await prepareHeadphonesForIncomingHandoff(
            macAddress: targetMac,
            mode: mode,
            autoManageBluetooth: autoManageBluetooth,
            timeoutMs: timeoutMs
        )
    }

    private func ensureBluetoothPowerOn(autoManageBluetooth: Bool) async -> BluetoothHandoffResult? {
        await backend.ensureAuthorizationInitialized()
        if backend.isAuthorizationDenied() {
            return .failed(
                reason: .bluetoothUnavailable,
                message: "Разрешите Bluetooth для flow~ в «Системные настройки → Конфиденциальность → Bluetooth»"
            )
        }
        if backend.isPowerOn() {
            return nil
        }
        guard autoManageBluetooth else {
            return .failed(
                reason: .bluetoothUnavailable,
                message: "Bluetooth на Mac выключен (авто-управление отключено)"
            )
        }
        guard backend.canTogglePower else {
            return .failed(
                reason: .bluetoothUnavailable,
                message: "Недоступно управление питанием Bluetooth на Mac"
            )
        }
        guard backend.setPower(enabled: true) else {
            return .failed(
                reason: .bluetoothUnavailable,
                message: "Не удалось включить Bluetooth на Mac"
            )
        }
        didFlowEnableBluetooth = true

        let ready = await waitForBluetoothPowerOn()
        if !ready {
            await restoreBluetoothAfterAbort(autoManageBluetooth: autoManageBluetooth)
            return .failed(
                reason: .bluetoothUnavailable,
                message: "Контроллер Bluetooth Mac не вышел в готовность — проверьте доступ Bluetooth в Настройках macOS"
            )
        }
        return nil
    }

    /// Ensures Bluetooth is ready (waiting up to 2s if turned on by FlowSync) and connects to `headphoneMac`
    /// via `IOBluetoothDevice.openConnection()` (1 retry after 600ms, 7s total timeout + 250ms routing stabilization).
    public func prepareHeadphonesForIncomingHandoff(
        macAddress: String?,
        mode: HeadphoneMode,
        autoManageBluetooth: Bool,
        timeoutMs: Int? = nil
    ) async -> BluetoothHandoffResult {
        guard mode != .speakersOnly else {
            return .skipped(reason: "speakersOnly mode")
        }

        idlePowerOffTask?.cancel()
        idlePowerOffTask = nil

        guard let rawMac = macAddress?.trimmingCharacters(in: .whitespacesAndNewlines), !rawMac.isEmpty else {
            return .skipped(reason: "No headphone MAC provided")
        }
        let targetMac = Self.normalizeMacAddress(rawMac)
        let targetName = backend.pairedDevices().first(where: { $0.address == targetMac })?.name

        // Never attempt audio handoff connection to a HID device.
        if let known = backend.pairedDevices().first(where: { $0.address == targetMac }), known.isHIDDevice {
            return .skipped(reason: "Target device is HID peripheral")
        }

        // 1. Ensure Bluetooth controller is powered on.
        if !backend.isPowerOn() {
            guard autoManageBluetooth else {
                return .failed(
                    reason: .bluetoothUnavailable,
                    message: "Bluetooth на Mac выключен (авто-управление отключено)"
                )
            }
            guard backend.canTogglePower else {
                return .failed(
                    reason: .bluetoothUnavailable,
                    message: "Недоступно управление питанием Bluetooth на Mac"
                )
            }
            guard backend.setPower(enabled: true) else {
                return .failed(
                    reason: .bluetoothUnavailable,
                    message: "Не удалось включить Bluetooth на Mac"
                )
            }
            didFlowEnableBluetooth = true

            let ready = await waitForBluetoothPowerOn()
            if !ready {
                await restoreBluetoothAfterAbort(autoManageBluetooth: autoManageBluetooth)
                return .failed(
                    reason: .bluetoothUnavailable,
                    message: "Контроллер Bluetooth Mac не вышел в готовность за 2 с"
                )
            }
        }

        // 2. Clean single-attempt connect (5s timeout), at most 1 retry after 1500ms if still disconnected.
        let singleAttemptTimeoutMs = max(100, min(timing.connectTimeoutMs, timeoutMs ?? timing.connectTimeoutMs))
        logBt("BT_CONNECT_START", "attempt=1 mac=\(targetMac)")
        let attempt1Deadline = ContinuousClock.now + .milliseconds(singleAttemptTimeoutMs)
        var connected = await attemptConnectWithDeadline(address: targetMac, deadline: attempt1Deadline)

        if !connected && !Task.isCancelled {
            let currentlyUp = backend.pairedDevices().first(where: { $0.address == targetMac })?.isConnected ?? false
            if currentlyUp {
                connected = true
            } else {
                if timing.retryDelayMs > 0 {
                    try? await Task.sleep(for: .milliseconds(timing.retryDelayMs))
                }
                if !Task.isCancelled {
                    let upAfterWait = backend.pairedDevices().first(where: { $0.address == targetMac })?.isConnected ?? false
                    if upAfterWait {
                        connected = true
                    } else {
                        logBt("BT_CONNECT_START", "attempt=2 mac=\(targetMac)")
                        let attempt2Deadline = ContinuousClock.now + .milliseconds(singleAttemptTimeoutMs)
                        connected = await attemptConnectWithDeadline(address: targetMac, deadline: attempt2Deadline)
                    }
                }
            }
        }

        guard connected else {
            await restoreBluetoothAfterAbort(autoManageBluetooth: autoManageBluetooth)
            return .failed(
                reason: .headphonesConnectTimeout,
                message: "Не удалось подключить наушники к Mac"
            )
        }
        logBt("BT_CONNECTED", "mac=\(targetMac)")

        // 3. Wait for BT audio sink in CoreAudio, switch default output, and stabilize buffer (350ms).
        let routeReady = await waitForAudioRouteReady(bluetoothName: targetName)
        if timing.routingStabilizationMs > 0 {
            try? await Task.sleep(for: .milliseconds(timing.routingStabilizationMs))
        }
        logBt("AUDIO_ROUTE_READY", "routeReady=\(routeReady) mac=\(targetMac)")

        return .connected
    }

    // MARK: - Outgoing Handoff (Mac -> Android) & Abort Rollback

    /// Cleanly disconnects target BT audio headphones, waits for both `!device.isConnected` and
    /// disappearance from CoreAudio output devices, then holds an 800ms RF Guard Cooldown.
    /// Does NOT immediately power off the BT controller (schedules deferred idle timer instead).
    public func releaseHeadphonesCleanly(
        macAddress: String?,
        mode: HeadphoneMode,
        autoManageBluetooth: Bool
    ) async -> BluetoothReleaseResult {
        idlePowerOffTask?.cancel()
        idlePowerOffTask = nil

        let normalizedTarget = macAddress.map(Self.normalizeMacAddress)
        var aclDisconnected = true

        if mode == .singlePointAuto {
            let devices = backend.pairedDevices()
            let targets: [BluetoothDeviceSnapshot]
            if let target = normalizedTarget, !target.isEmpty {
                let matched = devices.filter { $0.address == target && !$0.isHIDDevice && $0.isAudioDevice && $0.isConnected }
                targets = matched.isEmpty ? [BluetoothDeviceSnapshot(address: target, name: target, isConnected: true, deviceClassMajor: 0x04)] : matched
            } else {
                targets = devices.filter { !$0.isHIDDevice && $0.isAudioDevice && $0.isConnected }
            }

            if !targets.isEmpty {
                logBt("BT_DISCONNECT_START", "targets=\(targets.map(\.address).joined(separator: ","))")
                for dev in targets {
                    _ = await backend.closeConnection(address: dev.address)
                }

                aclDisconnected = false
                let releaseDeadline = ContinuousClock.now + .milliseconds(max(300, timing.disconnectTimeoutMs))
                while ContinuousClock.now < releaseDeadline {
                    let stillConnected = backend.pairedDevices().contains { dev in
                        dev.isConnected && targets.contains(where: { Self.normalizeMacAddress($0.address) == Self.normalizeMacAddress(dev.address) })
                    }
                    let routeGone: Bool
                    if let absentCheck = audioRouteAbsentCheck {
                        routeGone = await absentCheck(targets.first?.name)
                    } else {
                        routeGone = await isBluetoothRouteAbsentInCoreAudio(names: targets.map(\.name))
                    }
                    if !stillConnected && routeGone {
                        aclDisconnected = true
                        break
                    }
                    try? await Task.sleep(for: .milliseconds(80))
                }

                if aclDisconnected {
                    logBt("BT_ACL_DISCONNECTED", "targets=\(targets.map(\.address).joined(separator: ","))")
                    if timing.rfGuardCooldownMs > 0 {
                        try? await Task.sleep(for: .milliseconds(timing.rfGuardCooldownMs))
                    }
                    logBt("RF_COOLDOWN_DONE", "cooldown=\(timing.rfGuardCooldownMs)ms")
                } else {
                    logBt("BT_ACL_TIMEOUT", "targets=\(targets.map(\.address).joined(separator: ","))")
                }
            }
        }

        if autoManageBluetooth && didFlowEnableBluetooth {
            scheduleIdleBluetoothPowerOff(
                autoManageBluetooth: autoManageBluetooth,
                excludingAudioAddress: normalizedTarget
            )
        }

        return BluetoothReleaseResult(aclDisconnected: aclDisconnected, powerTurnedOff: false)
    }

    @discardableResult
    public func releaseHeadphonesForOutgoingHandoff(
        macAddress: String?,
        mode: HeadphoneMode,
        autoManageBluetooth: Bool
    ) async -> Bool {
        let result = await releaseHeadphonesCleanly(
            macAddress: macAddress,
            mode: mode,
            autoManageBluetooth: autoManageBluetooth
        )
        return result.aclDisconnected
    }

    /// Schedules deferred idle BT power-off (45-60s) instead of cutting HCI power mid-handoff.
    public func scheduleIdleBluetoothPowerOff(
        autoManageBluetooth: Bool,
        excludingAudioAddress: String? = nil
    ) {
        idlePowerOffTask?.cancel()
        guard autoManageBluetooth, didFlowEnableBluetooth else { return }
        let delayMs = max(100, timing.idlePowerOffDelayMs)
        idlePowerOffTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(delayMs))
            guard !Task.isCancelled, let self else { return }
            _ = await self.disableBluetoothIfSafe(
                autoManageBluetooth: autoManageBluetooth,
                excludingAudioAddress: excludingAudioAddress
            )
        }
    }

    /// Schedules deferred Bluetooth power restore if FlowSync turned it on during a failed/aborted handoff,
    /// without cutting HCI power immediately.
    @discardableResult
    public func restoreBluetoothAfterAbort(autoManageBluetooth: Bool) async -> Bool {
        scheduleIdleBluetoothPowerOff(
            autoManageBluetooth: autoManageBluetooth,
            excludingAudioAddress: nil
        )
        return false
    }

    /// Evaluates the 3 HID protection rules against live `pairedDevices()` and disables BT only if safe.
    @discardableResult
    public func disableBluetoothIfSafe(
        autoManageBluetooth: Bool,
        excludingAudioAddress: String? = nil
    ) async -> Bool {
        let devices = backend.pairedDevices()
        let hasBleSync = await isBleSyncActiveProvider?() ?? false
        let allowed = Self.shouldDisableBluetooth(
            autoManageBluetooth: autoManageBluetooth,
            didFlowEnableBluetooth: didFlowEnableBluetooth,
            canToggleBluetoothPower: backend.canTogglePower,
            pairedDevices: devices,
            excludingAudioAddress: excludingAudioAddress,
            hasActiveBleSyncSession: hasBleSync
        )
        guard allowed else {
            return false
        }

        let turnedOff = backend.setPower(enabled: false)
        if turnedOff {
            didFlowEnableBluetooth = false
        }
        return turnedOff
    }

    /// Test / diagnostics helper to inspect current `didFlowEnableBluetooth` flag.
    public func resetFlowEnabledFlagForTesting(_ value: Bool = false) {
        didFlowEnableBluetooth = value
    }

    // MARK: - Private Helpers

    private func waitForBluetoothPowerOn() async -> Bool {
        if backend.isPowerOn() {
            return true
        }
        let deadline = ContinuousClock.now + .milliseconds(timing.powerReadyTimeoutMs)
        let pollInterval = Duration.milliseconds(max(10, timing.powerPollIntervalMs))

        while ContinuousClock.now < deadline {
            try? await Task.sleep(for: pollInterval)
            if Task.isCancelled { return false }
            if backend.isPowerOn() {
                return true
            }
        }
        return backend.isPowerOn()
    }

    private func attemptConnectWithDeadline(address: String, deadline: ContinuousClock.Instant) async -> Bool {
        let now = ContinuousClock.now
        guard now < deadline else { return false }

        let remainingDuration = now.duration(to: deadline)
        return await withTaskGroup(of: Bool.self) { group in
            group.addTask {
                await self.backend.openConnection(address: address)
            }
            group.addTask {
                try? await Task.sleep(for: remainingDuration)
                return false
            }

            let first = await group.next() ?? false
            group.cancelAll()
            return first
        }
    }

    private func waitForAudioRouteReady(bluetoothName: String?) async -> Bool {
        if let customCheck = audioRouteReadyCheck {
            return await customCheck(bluetoothName)
        }
        let timeoutMs = max(200, timing.audioRouteWaitTimeoutMs)
        let deadline = ContinuousClock.now + .milliseconds(timeoutMs)
        while ContinuousClock.now < deadline {
            let switched = await MainActor.run { () -> Bool in
                CoreAudioDeviceManager.shared.refreshDevices()
                if let btName = bluetoothName, !btName.isEmpty {
                    let hasBt = CoreAudioDeviceManager.shared.outputDevices.contains {
                        $0.transport == .bluetooth && (
                            $0.name.caseInsensitiveCompare(btName) == .orderedSame ||
                            $0.name.localizedCaseInsensitiveContains(btName) ||
                            btName.localizedCaseInsensitiveContains($0.name)
                        )
                    }
                    if hasBt {
                        return CoreAudioDeviceManager.shared.setDefaultOutputDevice(matchingBluetoothName: btName)
                    }
                    return false
                } else {
                    return CoreAudioDeviceManager.shared.outputDevices.contains { $0.transport == .bluetooth }
                }
            }
            if switched { return true }
            try? await Task.sleep(for: .milliseconds(100))
        }
        return false
    }

    private func isBluetoothRouteAbsentInCoreAudio(names: [String]) async -> Bool {
        await MainActor.run {
            CoreAudioDeviceManager.shared.refreshDevices()
            let outputs = CoreAudioDeviceManager.shared.outputDevices
            if names.isEmpty {
                return !outputs.contains(where: { $0.transport == .bluetooth })
            }
            return !outputs.contains { dev in
                dev.transport == .bluetooth && names.contains { name in
                    dev.name.caseInsensitiveCompare(name) == .orderedSame ||
                    dev.name.localizedCaseInsensitiveContains(name) ||
                    name.localizedCaseInsensitiveContains(dev.name)
                }
            }
        }
    }
}
