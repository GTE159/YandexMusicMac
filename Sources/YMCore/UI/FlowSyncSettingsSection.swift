import SwiftUI
#if canImport(AppKit)
import AppKit
#endif

/// FlowSync v1 configuration section embedded inside `SettingsView`.
public struct FlowSyncSettingsSection: View {
    @UIState private var coordinator = FlowSyncCoordinator.shared

    public init() {}

    public var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(alignment: .top, spacing: 12) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Синхронизация и Handoff по локальной сети")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(YMTheme.fg)
                    Text("Бесшовная передача воспроизведения между Mac и Android, пульт управления и умный перехват Bluetooth-наушников.")
                        .font(.caption)
                        .foregroundStyle(YMTheme.fg60)
                }

                Spacer()

                Toggle("", isOn: Binding(
                    get: { coordinator.isEnabled },
                    set: { coordinator.isEnabled = $0 }
                ))
                .toggleStyle(.switch)
                .labelsHidden()
            }

            if coordinator.isEnabled {
                connectionStatusCard

                HStack(spacing: 12) {
                    Text("Режим транспорта:")
                        .font(.system(size: 13))
                        .foregroundStyle(YMTheme.fg80)

                    YMPopupMenu(
                        selectedTitle: transportModeTitle(coordinator.transportMode),
                        options: [
                            (FlowSyncTransportMode.auto, "Авто (Wi-Fi + BLE)"),
                            (FlowSyncTransportMode.lanOnly, "Только Wi-Fi"),
                            (FlowSyncTransportMode.bleOnly, "Только Bluetooth LE")
                        ],
                        selection: Binding(
                            get: { coordinator.transportMode },
                            set: { coordinator.transportMode = $0 }
                        ),
                        width: 220
                    )
                }

                if let err = coordinator.lastErrorMessage, !err.isEmpty {
                    Text(err)
                        .font(.caption)
                        .foregroundStyle(.orange)
                }

                // Pairing ("Подключить телефон" + 6-digit PIN + 120s timer)
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 12) {
                        if let session = coordinator.pairingSession {
                            VStack(alignment: .leading, spacing: 4) {
                                Text("Одноразовый PIN для телефона:")
                                    .font(.caption)
                                    .foregroundStyle(YMTheme.fg60)

                                HStack(spacing: 14) {
                                    Text(formattedPIN(session.pin))
                                        .font(.system(size: 26, weight: .bold, design: .monospaced))
                                        .foregroundStyle(YMTheme.accent)

                                    VStack(alignment: .leading, spacing: 2) {
                                        Text("Действует: \(coordinator.pairingRemainingSeconds) с")
                                            .font(.caption.monospacedDigit())
                                            .foregroundStyle(coordinator.pairingRemainingSeconds <= 20 ? .orange : YMTheme.fg60)
                                        Text("Введите этот код в FlowAndroid")
                                            .font(.caption2)
                                            .foregroundStyle(YMTheme.fg40)
                                    }
                                }
                            }

                            Spacer()

                            Button("Отменить") {
                                Task { await coordinator.cancelPairing() }
                            }
                            .buttonStyle(YMGlassPillButtonStyle(primary: false, height: 30))
                        } else {
                            Button {
                                Task { await coordinator.startPairing() }
                            } label: {
                                Label("Подключить телефон", systemImage: "iphone.gen3.radiowaves.left.and.right")
                            }
                            .buttonStyle(YMGlassPillButtonStyle(primary: true, height: 32))

                            Spacer()
                        }
                    }
                }
                .padding(12)
                .background(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(YMTheme.surfaceComponent)
                        .overlay(
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .strokeBorder(YMTheme.border, lineWidth: 1)
                        )
                )

                // Paired Devices List
                VStack(alignment: .leading, spacing: 8) {
                    Text("Сопряжённые устройства")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(YMTheme.fg)

                    if coordinator.pairedPeers.isEmpty {
                        Text("Нет сопряжённых телефонов. Нажмите «Подключить телефон», чтобы сгенерировать 6-значный PIN.")
                            .font(.caption)
                            .foregroundStyle(YMTheme.fg40)
                            .padding(.vertical, 2)
                    } else {
                        VStack(spacing: 6) {
                            ForEach(coordinator.pairedPeers) { peer in
                                let isOnline = coordinator.connectedPeer?.peerId == peer.peerDeviceId
                                HStack(spacing: 10) {
                                    Circle()
                                        .fill(isOnline ? Color.green : YMTheme.fg40.opacity(0.4))
                                        .frame(width: 8, height: 8)

                                    Image(systemName: "iphone")
                                        .foregroundStyle(YMTheme.fg60)

                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(peer.peerName)
                                            .font(.system(size: 13, weight: .medium))
                                            .foregroundStyle(YMTheme.fg)

                                        HStack(spacing: 8) {
                                            Text("ID: \(peer.peerDeviceId.prefix(8))")
                                            if let mac = peer.peerMacAddress, !mac.isEmpty {
                                                Text("MAC: \(mac)")
                                            }
                                            if isOnline {
                                                let channelLabel = coordinator.activeChannel == .ble ? "Подключён · BLE" : "Подключён · Wi-Fi"
                                                Text(channelLabel)
                                                    .foregroundColor(coordinator.activeChannel == .ble ? .blue : .green)
                                            } else {
                                                Text("Не в сети")
                                                    .foregroundColor(.secondary)
                                            }
                                        }
                                        .font(.caption2.monospaced())
                                        .foregroundStyle(YMTheme.fg60)
                                    }

                                    Spacer()

                                    Button("Удалить") {
                                        Task { await coordinator.unpairPeer(deviceId: peer.peerDeviceId) }
                                    }
                                    .buttonStyle(YMGlassPillButtonStyle(primary: false, height: 26))
                                }
                                .padding(.horizontal, 12)
                                .padding(.vertical, 8)
                                .background(
                                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                                        .fill(YMTheme.surfaceComponent)
                                )
                            }
                        }
                    }
                }

                Divider()
                    .overlay(YMTheme.border)

                // Bluetooth & Handoff Behavior
                VStack(alignment: .leading, spacing: 12) {
                    Text("Bluetooth и передача наушников")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(YMTheme.fg)

                    Toggle(
                        "Авто-управление Bluetooth Mac",
                        isOn: Binding(
                            get: { coordinator.autoManageBluetooth },
                            set: { coordinator.autoManageBluetooth = $0 }
                        )
                    )
                    .toggleStyle(.checkbox)
                    .font(.system(size: 13))
                    .foregroundStyle(YMTheme.fg)

                    Text("При возврате наушников на телефон Mac выключит Bluetooth только если сам включал его и к Mac не подключены мыши, клавиатуры или трекпады (защита HID).")
                        .font(.caption)
                        .foregroundStyle(YMTheme.fg40)

                    if !coordinator.canToggleBluetoothPower {
                        Text("Внимание: системный API переключения питания Bluetooth недоступен — управление питанием BT отключено автоматически.")
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }

                    HStack(spacing: 12) {
                        Text("Режим наушников:")
                            .font(.system(size: 13))
                            .foregroundStyle(YMTheme.fg80)

                        YMPopupMenu(
                            selectedTitle: headphoneModeTitle(coordinator.headphoneMode),
                            options: [
                                (HeadphoneMode.singlePointAuto, "Авто-перехват (Single-Point)"),
                                (HeadphoneMode.multipoint, "Multipoint (не отключать)"),
                                (HeadphoneMode.speakersOnly, "Только динамики")
                            ],
                            selection: Binding(
                                get: { coordinator.headphoneMode },
                                set: { coordinator.headphoneMode = $0 }
                            ),
                            width: 250
                        )
                    }

                    if !coordinator.pairedAudioDevices.isEmpty {
                        HStack(spacing: 12) {
                            Text("Предпочитаемые наушники:")
                                .font(.system(size: 13))
                                .foregroundStyle(YMTheme.fg80)

                            YMPopupMenu(
                                selectedTitle: selectedHeadphoneTitle,
                                options: headphoneDeviceOptions,
                                selection: Binding(
                                    get: { coordinator.preferredHeadphoneMac ?? "" },
                                    set: { newMac in
                                        if newMac.isEmpty {
                                            coordinator.preferredHeadphoneMac = nil
                                            coordinator.preferredHeadphoneName = nil
                                        } else {
                                            coordinator.preferredHeadphoneMac = newMac
                                            coordinator.preferredHeadphoneName = coordinator.pairedAudioDevices.first(where: { $0.address == newMac })?.name
                                        }
                                    }
                                ),
                                width: 270
                            )
                        }
                    }

                    HStack(spacing: 12) {
                        Text("Таймер потери пульта:")
                            .font(.system(size: 13))
                            .foregroundStyle(YMTheme.fg80)

                        YMPopupMenu(
                            selectedTitle: inactivityTitle(coordinator.pauseOnRemoteLostTimeoutMinutes),
                            options: [
                                (1, "1 мин"),
                                (5, "5 мин (По умолчанию)"),
                                (15, "15 мин"),
                                (0, "Отключён")
                            ],
                            selection: Binding(
                                get: { coordinator.pauseOnRemoteLostTimeoutMinutes },
                                set: { coordinator.pauseOnRemoteLostTimeoutMinutes = $0 }
                            ),
                            width: 210
                        )
                    }
                }
            }
        }
        .task {
            await coordinator.refreshSystemInfo()
        }
    }

    private var connectionStatusCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                if let peer = coordinator.connectedPeer {
                    Circle()
                        .fill(coordinator.isPeerTemporarilyDisconnected ? Color.orange : Color.green)
                        .frame(width: 9, height: 9)

                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            Text(coordinator.isPeerTemporarilyDisconnected ? "Восстановление связи с \(peer.peerName)..." : "Подключён телефон: \(peer.peerName)")
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(YMTheme.fg)

                            if coordinator.activeChannel != .none {
                                let isBle = coordinator.activeChannel == .ble
                                let rttSuffix = coordinator.rttMs > 0 ? " · \(Int(coordinator.rttMs.rounded())) мс" : ""
                                HStack(spacing: 4) {
                                    Image(systemName: isBle ? "dot.radiowaves.left.and.right" : "wifi")
                                        .font(.system(size: 10, weight: .semibold))
                                    Text((isBle ? "Bluetooth LE" : "Wi-Fi LAN") + rttSuffix)
                                        .font(.system(size: 10, weight: .bold, design: .monospaced))
                                }
                                .foregroundStyle(isBle ? Color.blue : Color.green)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(
                                    Capsule()
                                        .fill((isBle ? Color.blue : Color.green).opacity(0.14))
                                )
                            }
                        }

                        Text(coordinator.isLocalOwner ? "Владелец: этот Mac" : "Владелец: \(peer.peerName) (режим пульта)")
                            .font(.caption)
                            .foregroundStyle(YMTheme.fg60)
                    }

                    Spacer()

                    if coordinator.isLocalOwner {
                        Button {
                            Task { await coordinator.initiateHandoffToPeer() }
                        } label: {
                            Label("Передать на телефон", systemImage: "iphone.and.arrow.forward")
                        }
                        .buttonStyle(YMGlassPillButtonStyle(primary: false, height: 30))
                        .disabled(coordinator.handoffState.isInProgress)
                    } else {
                        Button {
                            Task { await coordinator.initiateHandoffToLocal() }
                        } label: {
                            Label("Вернуть на Mac", systemImage: "laptopcomputer.and.arrow.down")
                        }
                        .buttonStyle(YMGlassPillButtonStyle(primary: true, height: 30))
                        .disabled(coordinator.handoffState.isInProgress)
                    }
                } else if !coordinator.pairedPeers.isEmpty {
                    let peerName = coordinator.lastKnownPeer?.peerName ?? coordinator.pairedPeers.first?.peerName ?? "Телефон"
                    Circle()
                        .fill(Color.orange)
                        .frame(width: 9, height: 9)

                    VStack(alignment: .leading, spacing: 2) {
                        Text("В режиме сна · \(peerName)")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(YMTheme.fg)
                        Text(statusDescription)
                            .font(.caption)
                            .foregroundStyle(YMTheme.fg60)
                    }

                    Spacer()
                } else {
                    Circle()
                        .fill(statusColor)
                        .frame(width: 9, height: 9)

                    Text(statusDescription)
                        .font(.system(size: 12))
                        .foregroundStyle(YMTheme.fg60)

                    Spacer()
                }
            }

            if coordinator.transportMode == .auto || coordinator.transportMode == .bleOnly {
                bleServerStatusRow
            }
        }
        .padding(12)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(YMTheme.surfaceComponent)
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(YMTheme.border, lineWidth: 1)
                )
        )
    }

    @ViewBuilder
    private var bleServerStatusRow: some View {
        let (dotColor, text, showSettingsButton): (Color, String, Bool) = {
            switch coordinator.bleStatus {
            case .advertising:
                return (.blue, "Bluetooth LE готов к подключению", false)
            case .connected:
                return (.green, "Bluetooth LE подключён", false)
            case .bluetoothOff:
                return (.orange, "Bluetooth выключен", false)
            case .unauthorized:
                return (.red, "Нет разрешения Bluetooth", true)
            case .starting:
                return (.blue, "Запуск Bluetooth LE…", false)
            case .failed(let msg):
                return (.red, "Bluetooth LE: \(msg)", false)
            case .stopped:
                return (YMTheme.fg40, "Bluetooth LE остановлен", false)
            }
        }()

        Divider()
            .overlay(YMTheme.border)

        HStack(spacing: 8) {
            Circle()
                .fill(dotColor)
                .frame(width: 7, height: 7)
            Image(systemName: "dot.radiowaves.left.and.right")
                .font(.system(size: 11))
                .foregroundStyle(dotColor)
            Text(text)
                .font(.caption)
                .foregroundStyle(YMTheme.fg80)
            Spacer()
            if showSettingsButton {
                Button("Открыть Системные настройки") {
                    #if canImport(AppKit)
                    if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Bluetooth") {
                        NSWorkspace.shared.open(url)
                    }
                    #endif
                }
                .buttonStyle(YMGlassPillButtonStyle(primary: false, height: 24))
            }
        }
    }

    private var headphoneDeviceOptions: [(String, String)] {
        let poolBluetooth = coordinator.sharedAudioPool.filter { $0.transport == .bluetooth && $0.bluetoothMac != nil }
        if !poolBluetooth.isEmpty {
            return [("", "Авто (активное устройство)")] + poolBluetooth.map { dev in
                let mac = dev.bluetoothMac ?? ""
                let connLabel = dev.isConnectedOnMac ? " · Mac" : (dev.isConnectedOnAndroid ? " · Телефон" : "")
                return (mac, "\(dev.name)\(connLabel) (\(mac))")
            }
        }
        return [("", "Авто (активное устройство)")] + coordinator.pairedAudioDevices.map {
            ($0.address, "\($0.name) (\($0.address))")
        }
    }

    private var selectedHeadphoneTitle: String {
        let current = coordinator.preferredHeadphoneMac ?? ""
        return headphoneDeviceOptions.first(where: { $0.0 == current })?.1 ?? "Авто (активное устройство)"
    }

    private func transportModeTitle(_ mode: FlowSyncTransportMode) -> String {
        switch mode {
        case .auto: return "Авто (Wi-Fi + BLE)"
        case .lanOnly: return "Только Wi-Fi"
        case .bleOnly: return "Только Bluetooth LE"
        }
    }

    private func headphoneModeTitle(_ mode: HeadphoneMode) -> String {
        switch mode {
        case .singlePointAuto: return "Авто-перехват (Single-Point)"
        case .multipoint: return "Multipoint (не отключать)"
        case .speakersOnly: return "Только динамики"
        }
    }

    private func inactivityTitle(_ minutes: Int) -> String {
        switch minutes {
        case 1: return "1 мин"
        case 5: return "5 мин (По умолчанию)"
        case 15: return "15 мин"
        default: return "Отключён"
        }
    }

    private var statusColor: Color {
        switch coordinator.transportState {
        case .listening: return .blue
        case .connected: return .green
        case .starting: return .orange
        case .failed: return .red
        case .stopped: return .secondary
        }
    }

    private var statusDescription: String {
        switch coordinator.transportState {
        case .listening(let port):
            return "Ожидание подключения телефона по Wi-Fi (Bonjour, порт \(port))"
        case .starting:
            return "Запуск локального сервера FlowSync..."
        case .connected(_, let peerName):
            return "Подключён: \(peerName)"
        case .failed(let message):
            return "Ошибка FlowSync: \(message)"
        case .stopped:
            return "FlowSync остановлен"
        }
    }

    private func formattedPIN(_ pin: String) -> String {
        guard pin.count == 6 else { return pin }
        let mid = pin.index(pin.startIndex, offsetBy: 3)
        return "\(pin[..<mid]) \(pin[mid...])"
    }
}
