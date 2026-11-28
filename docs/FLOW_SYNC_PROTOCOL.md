# FlowSync v1 — Unified Handoff & Remote Control Protocol

> **Статус:** Финальная спецификация контракта (v1.0)
> **Репозитории:** `YandexMusicMac` (macOS, Swift 6.4) ↔ `FlowAndroid` (Android, Kotlin / Media3)
> **Правило:** Этот документ **побайтово и семантически идентичен** в обоих репозиториях (`docs/FLOW_SYNC_PROTOCOL.md`). Имена JSON-полей, enum-значения, коды ошибок и формула HMAC должны строго совпадать между Swift и Kotlin.

---

## 0. Core Product Principles (Не нарушать)

1. **State Handoff, а не перегон аудио по Bluetooth:** активное устройство воспроизведения (**Owner**) всегда забирает оригинальный аудиопоток (Lossless FLAC / AAC) напрямую с CDN Яндекса (или из собственного зашифрованного `.ymo`-кэша). Между устройствами ходят только лёгкие JSON-сообщения состояния и команд.
2. **Единый владелец воспроизведения (Single Active Owner):** в каждый момент времени играет строго одно устройство (`activeOwnerId`). Только оно отправляет телеметрию в Яндекс Rotor (`trackStarted`, `trackFinished`, `skip`) и догружает следующие батчи «Моей волны». Второе устройство работает в режиме пульта (**Remote Controller**).
3. **Транзакционный Hand-off с обязательным откатом:** ни один сбой (спящий Mac, обрыв Wi-Fi, разряженные наушники, таймаут BT) не должен «подвешивать» UI или оставлять оба устройства в несогласованном состоянии.
4. **Безопасность в локальной сети:** никакого открытого WebSocket без аутентификации (он управляет Bluetooth и звуком Mac). Обязательное сопряжение по 6-значному PIN + HMAC-SHA256 challenge-response + проверка совпадения хеша аккаунта Яндекс (`uidHash`).
5. **Область v1:**
   - Локальный транспорт **Wi-Fi LAN (mDNS + WebSocket)**
   - **Wake-on-LAN** (пробуждение Mac с Android)
   - **Умный Bluetooth-перехват наушников** (с защитой HID-устройств на Mac и учётом ограничений Android 12–15)
   - **Полный Remote Control** с экрана блокировки и кнопок громкости Android (`SimpleBasePlayer` в `MediaSessionService`)
   - Прямой стрим PCM/Opus и облачный протокол Ynison в v1 **НЕ реализуются** (оставляется интерфейс `FlowSyncTransport` для подключения BLE GATT / Ynison в v2).

---

## 1. Обнаружение устройств (mDNS / Bonjour)

- **Service Type:** `_flowsync._tcp.`
- **Роли в LAN:**
  - **macOS** всегда поднимает локальный WebSocket-сервер (`NWListener` из `Network.framework`, эфемерный порт, объявляет сервис через Bonjour).
  - **Android** обнаруживает Mac через `NsdManager` и выступает WebSocket-клиентом (`OkHttp`).
  - *(Фиксированная сервер/клиент топология устраняет гонку одновременных встречных подключений и ограничения Android в фоне).*
- **TXT-записи mDNS (без утечки токенов и открытого UID!):**
  - `v=1`
  - `id=<deviceId>` — стабильный UUID устройства
  - `name=<displayName>` — отображаемое имя (например, `MacBook Pro`)
  - `platform=macos`
  - `uidHash=<первые 12 hex-символов (lowercase) SHA256(ownerUid)>`
  - `mac=<Wi-Fi/Ethernet MAC для WoL, опционально, например AA:BB:CC:DD:EE:FF>`
- **Правило видимости:** Android показывает в списке устройств только те инстансы, у которых `uidHash` совпадает с текущим авторизованным пользователем (либо помечает несовпадение и запрещает синк между разными аккаунтами).

---

## 2. Сопряжение (Pairing) и Аутентификация

### 2.1. Вычисление `uidHash`
- Вход: `ownerUid` (строковый ID аккаунта Яндекс Музыки, без пробелов).
- Алгоритм: `SHA-256(UTF8(ownerUid))` → нижний регистр hex → первые **12** символов.

### 2.2. Первичное сопряжение (Pairing)
1. На Mac в настройках FlowSync пользователь нажимает «Подключить телефон» → Mac генерирует одноразовый 6-значный цифровой PIN (`"000000"..."999999"`, `TTL = 120` секунд) и открывает окно приёма pairing.
2. На Android пользователь выбирает найденный Mac и вводит 6-значный PIN.
3. По WebSocket Mac при открытии соединения шлёт `auth_challenge`, а Android в ответ отправляет `pair_request`:
   - `pair_request`:
     ```json
     {
       "deviceId": "uuid",
       "deviceName": "Pixel 9",
       "uidHash": "a1b2c3d4e5f6",
       "macAddress": "11:22:33:44:55:66",
       "pin": "123456"
     }
     ```
4. Mac проверяет: открыто ли окно pairing, не истёк ли TTL PIN (`<= 120s`), совпадает ли PIN (constant-time) и совпадает ли `uidHash` с текущим пользователем Mac.
   - Если `uidHash` не совпадает → `pair_confirm { accepted: false, reason: "ACCOUNT_MISMATCH" }` и закрытие сокета с кодом `4002`.
   - Если PIN неверен/просрочен/окно закрыто → `pair_confirm { accepted: false, reason: "INVALID_OR_EXPIRED_PIN" }` и закрытие сокета с кодом `4001`.
   - При успехе Mac генерирует криптографически стойкий 256-bit (32 байта) `sharedSecret` (Base64), сохраняет пару `{ peerDeviceId, peerName, sharedSecret, peerMacAddress }` в **Keychain** и отвечает:
     ```json
     {
       "accepted": true,
       "serverDeviceId": "uuid",
       "serverName": "MacBook Pro",
       "serverMacAddress": "AA:BB:CC:DD:EE:FF",
       "sharedSecret": "base64-encoded-32-bytes",
       "reason": null
     }
     ```
   - Android сохраняет `{ peerDeviceId, peerName, sharedSecret, peerMacAddress }` в **Android Keystore** (`SecureVault`).
   - Сразу после `pair_confirm(accepted: true)` Mac переводит соединение в аутентифицированное состояние и отправляет `auth_ok`.

### 2.3. Повторное подключение (Challenge-Response)
1. При открытии WebSocket Mac сразу шлёт `auth_challenge`:
   ```json
   {
     "nonce": "base64-16-bytes",
     "serverDeviceId": "uuid",
     "protocolVersion": 1
   }
   ```
2. Android декодирует `sharedSecret` из Base64 (ровно 32 байта ключа) и вычисляет:
   ```text
   hmac = Base64(HMAC_SHA256(key: Base64Decode(sharedSecret), data: UTF8(nonce + deviceId + uidHash)))
   ```
   И отправляет `auth_response`:
   ```json
   {
     "deviceId": "uuid",
     "deviceName": "Pixel 9",
     "uidHash": "a1b2c3d4e5f6",
     "macAddress": "11:22:33:44:55:66",
     "hmac": "base64-hmac-sha256"
   }
   ```
3. Mac проверяет:
   - Совпадение `uidHash` с текущим `ownerUidHash` Mac. При несовпадении → закрытие WebSocket с кодом `4002` (`ACCOUNT_MISMATCH`).
   - Наличие `peerDeviceId` в Keychain и валидность `hmac` (constant-time сравнение). При ошибке → закрытие WebSocket с кодом `4001` (`UNAUTHORIZED`).
4. При успехе Mac отправляет `auth_ok`:
   ```json
   {
     "stateSnapshot": { ... },
     "capabilities": {
       "supportsBtHandoff": true,
       "canToggleBluetoothPower": true,
       "supportsWol": true,
       "supportsLossless": true
     }
   }
   ```

### 2.4. Коды закрытия WebSocket
- `4001` — `UNAUTHORIZED` (неизвестное устройство, невалидный HMAC или неверный/просроченный PIN)
- `4002` — `ACCOUNT_MISMATCH` (`uidHash` клиента не совпадает с `uidHash` сервера)

---

## 3. Формат сообщений (JSON Envelope)

Все сообщения имеют единую JSON-обёртку:

```json
{
  "v": 1,
  "type": "state_sync",
  "msgId": "550e8400-e29b-41d4-a716-446655440000",
  "replyTo": null,
  "senderId": "device-uuid",
  "stateRevision": 42,
  "sentAtMs": 1732740000000,
  "payload": {}
}
```

### Допустимые значения `type`
- `pair_request`
- `pair_confirm`
- `auth_challenge`
- `auth_response`
- `auth_ok`
- `state_sync`
- `command`
- `handoff_prepare`
- `handoff_ready`
- `handoff_commit`
- `handoff_abort`
- `ping`
- `pong`
- `ack`
- `error`

### Правило `stateRevision`
- `stateRevision` — монотонно возрастающее целое `Int64`.
- Любое входящее сообщение `state_sync` с `stateRevision < lastAppliedRevision` отбрасывается (защита от гонок и устаревших пакетов).

---

## 4. Схемы Payload

### 4.1. `PlaybackStateSnapshot` (payload для `state_sync` и `auth_ok.stateSnapshot`)

```json
{
  "activeOwnerId": "mac-device-uuid",
  "isPlaying": true,
  "isBuffering": false,
  "positionMs": 45210,
  "durationMs": 215000,
  "playbackRate": 1.0,
  "volume": 0.75,
  "isVolumeFixed": false,
  "repeatMode": "off",
  "isShuffled": false,
  "lastPlayActionAtMs": 1732739995000,
  "audioOutputInfo": {
    "deviceName": "MacBook Pro Speakers",
    "transport": "builtIn",
    "codecDisplay": "FLAC 24-bit",
    "sampleRateHz": 96000,
    "bitDepth": 24,
    "isBitPerfect": false
  },
  "currentTrack": {
    "id": "12345678",
    "albumId": "9876",
    "title": "Track Title",
    "version": "Remastered",
    "artistNames": ["Artist One"],
    "artistIds": ["4321"],
    "coverUri": "avatars.yandex.net/get-music-content/123/%%",
    "durationMs": 215000,
    "hasLyrics": true,
    "isLiked": false
  },
  "queueVersion": 3,
  "currentQueueIndex": 12,
  "totalQueueCount": 140,
  "queueWindowStart": 7,
  "queueWindow": [ ... ],
  "rotorState": {
    "isWaveActive": true,
    "protocolMode": "auto",
    "sessionId": "session-abc",
    "batchId": "batch-xyz",
    "context": {
      "title": "Моя волна",
      "subtitle": "Персональный поток",
      "seeds": ["user:onyourwave"],
      "fallbackStationId": "user:onyourwave",
      "idForFrom": null,
      "fallbackTrackSeeds": []
    },
    "vibe": "default",
    "activeSavedWaveId": null,
    "excludedTrackIds": ["111", "222"],
    "recentSeenTrackIds": ["12345678"]
  }
}
```

#### Детали полей `PlaybackStateSnapshot`
- `playbackRate`: `1.0` если играет, `0.0` на паузе.
- `volume`: `0.0...1.0` (громкость активного устройства).
- `isVolumeFixed`: `true`, если на Mac активен Bit-Perfect Fixed Volume.
- `repeatMode`: `"off" | "all" | "one"`.
- `lastPlayActionAtMs`: epoch ms последнего явного действия Play (используется правилом **Last Active Play Wins** при реконнекте).
- `audioOutputInfo.transport`: `"builtIn" | "usb" | "bluetooth" | "other"`.
- **Queue Windowing:**
  - `queueVersion` увеличивается только при изменении состава или порядка очереди.
  - `queueWindow` содержит срез очереди максимум `[max(0, currentQueueIndex - 5) ... min(totalQueueCount - 1, currentQueueIndex + 25)]` (не более 31 трека). Никогда не сериализуется полный плейлист из тысяч треков.
  - При неизменном `queueVersion` поле `queueWindow` опускается / равно `null`.
- **`rotorState` (`RotorSyncDTO?`):**
  - `protocolMode`: `"auto" | "v2Only" | "v1Fallback"`.
  - `vibe`: `rawValue` пресета `YMWaveVibePreset` (`"default"`, `"energetic"`, `"discover"`, `"favorite"`, `"popular"`, `"calm"`, `"fun"`, `"sad"`, `"russian"`, `"not-russian"`, `"work"`, `"sport"`).
  - `excludedTrackIds`: максимум **30** элементов.
  - `recentSeenTrackIds`: максимум **100** элементов (для предотвращения повторов после handoff).

### 4.2. `CommandPayload` (payload для `command`)

```json
{
  "action": "seek",
  "positionMs": 60000
}
```

Поддерживаемые значения `action` и их параметры:
- `"play"`
- `"pause"`
- `"togglePlayPause"`
- `"next"`
- `"previous"`
- `"seek"` → `positionMs: Int64`
- `"setVolume"` → `volume: Float` (`0.0...1.0`)
- `"adjustVolume"` → `delta: Float`
- `"setRepeat"` → `repeatMode: "off" | "all" | "one"`
- `"toggleShuffle"`
- `"playQueueIndex"` → `index: Int`
- `"playTrackContext"` → `tracks: [SyncTrackDTO]`, `startIndex: Int`, `sourceTitle: String?`
- `"startWave"` → `context: WaveContextDTO`, `vibe: String`, `savedWaveId: String?`
- `"changeWaveVibe"` → `vibe: String`
- `"waveTuning"` → `signal: "moreLikeThis" | "lessLikeThis" | "moreDiversity"`
- `"toggleLike"` → `trackId: String`, `albumId: String?`

### 4.3. Транзакционный Hand-off (`handoff_*`) и `HeadphoneMode`

- `HeadphoneMode`: `"singlePointAuto" | "multipoint" | "speakersOnly"`
- `HandoffAbortReason`:
  - `"TIMEOUT"`
  - `"HEADPHONES_CONNECT_TIMEOUT"`
  - `"STREAM_ERROR"`
  - `"OFFLINE_NO_NETWORK"`
  - `"BLUETOOTH_UNAVAILABLE"`
  - `"USER_CANCELLED"`
  - `"PEER_DISCONNECTED"`

1. **`handoff_prepare`** (инициатор → целевое устройство):
   ```json
   {
     "targetOwnerId": "device-uuid",
     "snapshot": { ... },
     "transferHeadphones": true,
     "headphoneMode": "singlePointAuto",
     "headphoneMac": "AA:BB:CC:DD:EE:FF",
     "headphoneName": "Sony WH-1000XM5",
     "timeoutMs": 7000
   }
   ```
   *(Для `Mac → Android` инициатор Android может передавать `snapshot: null`, т.к. текущее состояние хранится на Mac).*
2. **`handoff_ready`** (целевое устройство → инициатор):
   ```json
   {
     "ready": true,
     "preparedTrackId": "12345678",
     "preparedPositionMs": 45210,
     "canToggleBluetoothPower": true
   }
   ```
3. **`handoff_commit`** (инициатор → целевое устройство):
   ```json
   {
     "newOwnerId": "device-uuid",
     "exactPositionMs": 45380,
     "wasPlaying": true,
     "snapshot": null
   }
   ```
   *(При сценарии `Mac → Android` Mac включает актуальный `snapshot` в `handoff_commit`).*
4. **`handoff_abort`** (любая сторона при таймауте/ошибке/разрыве):
   ```json
   {
     "reason": "HEADPHONES_CONNECT_TIMEOUT",
     "restoreOwnerId": "previous-owner-uuid",
     "message": "Не удалось подключить наушники к Mac"
   }
   ```

### 4.4. Служебные сообщения (`ping`, `pong`, `ack`, `error`)
- `ping`: `{ "clientTimeMs": 1732740000000 }`
- `pong`: `{ "clientTimeMs": 1732740000000, "serverTimeMs": 1732740000012 }`
- `ack`: `{ "status": "ok", "action": "seek" }` (ссылается через `replyTo` на `msgId` команды)
- `error`: `{ "code": "INVALID_COMMAND", "message": "Human-readable error", "recoverable": true }`

### 4.5. Расширения v1.1: Saved Waves Sync и Shared Audio Device Pool
- **`saved_waves_sync`**: двунаправленная LWW-синхронизация сохранённых волн (`SavedWavePresetDTO[]` + `deletedPresets: SavedWaveTombstoneDTO[]` с `updatedAtMs` / `deletedAtMs`), фильтруемая строго по `ownerUid`. Отправляется при подключении и при любом локальном создании/переименовании/удалении сохранённой волны.
- **`audio_pool_sync`**: публикует список локальных аудиовыходов и спаренных Bluetooth-наушников (`SharedAudioDeviceDTO[]` с единым `id = "bt:<MAC>"`, `hostPlatform`, `isConnectedOnMac`, `isConnectedOnAndroid`, `isSelected`), объединяемый обоими устройствами в общий пул.
- **`command(selectAudioOutput)`**: синхронно обновляет выбранные наушники (`headphoneMac`, `headphoneName`) на обоих устройствах или переключает локальный выход / инициирует handoff к целевой платформе (`targetPlatform`).
- **`handoff_ready.snapshot`**: опционально переносит актуальный `PlaybackStateSnapshot` с `queueWindow` при pull-запросах, чтобы очередь не обрезалась после queue-less heartbeat-ов.

---

## 5. Критичные системные требования (OS & Sync Gotchas)

### macOS (`YandexMusicMac`)
- **Swift 6.4 Strict Concurrency:** все DTO, транспорт, security и координатор полностью `Sendable` / `actor` / `@MainActor`-безопасны.
- **Приватные символы `IOBluetooth`:** `IOBluetoothPreferenceGetControllerPowerState` и `IOBluetoothPreferenceSetControllerPowerState` загружаются только динамически через `dlopen` / `dlsym`. При отсутствии символов возвращается `canToggleBluetoothPower = false` без падения.
- **Защита HID-устройств на Mac:** выключение Bluetooth допустимо **ТОЛЬКО** если одновременно: `autoManageBluetooth == true`, `didFlowEnableBluetooth == true`, и среди `IOBluetoothDevice.pairedDevices()` нет других подключённых устройств (особенно HID: мыши, клавиатуры, трекпады).
- **CoreAudio Hog Mode:** перед передачей воспроизведения с Mac или при уходе в Remote Controller обязательно освобождать эксклюзивный захват (`releaseDevice()`). При выводе на Bluetooth принудительно не запрашивать Hog Mode.
- **Keychain:** использовать существующий `KeychainManager.swift` для хранения `sharedSecret` и списка сопряжённых устройств.

### Android (`FlowAndroid`)
- **Защита WebSocket от Android Doze + экран блокировки:** в режиме Remote Controller `FlowPlaybackService` не останавливается, а переключает `MediaSession` на `RemoteSyncPlayer : SimpleBasePlayer` (Media3) с `DeviceInfo(PLAYBACK_TYPE_REMOTE, ...)` и обработкой команд громкости.
- **Bluetooth A2DP на Android 12–15 (API 31–35):** runtime-разрешение `BLUETOOTH_CONNECT`; скрытые `BluetoothA2dp.connect`/`disconnect` вызываются только через guarded reflection в `runCatching` с честным fallback-статусом в UI.
- **Keystore:** хранить `sharedSecret` через существующий `SecureVault` (`AES/GCM/NoPadding`, без `EncryptedSharedPreferences`).
- **Wake-on-LAN & Multicast:** `ACCESS_WIFI_STATE`, `CHANGE_WIFI_MULTICAST_STATE`; удерживать `WifiManager.MulticastLock` строго на время активного discovery.

### Общие правила синхронизации
- **Дрейф часов (Clock Skew):** никогда не сравнивать `Date.now()` двух устройств напрямую. Использовать локальный монотонный таймер (`systemUptime` / `elapsedRealtime`), `rttMs / 2` (по `ping`/`pong` раз в 15 с), heartbeat раз в 2 с и локальную интерполяцию раз в 200 мс.
- **Троттлинг и защита ползунка:** `seek` не чаще 150 мс + `seekLockUntil = now + 700ms`; громкость не чаще 100 мс.
- **Отсутствие двойной телеметрии Rotor:** только `activeOwnerId` вызывает `RotorService` (`trackStarted`, `trackFinished`, `skip`) и `fetchNextBatch`. При уходе в Remote Controller pending-телеметрия отменяется/подавляется (`isRemoteControlled = true`).
- **Кроссфейд vs Hand-off:** при `handoff_commit` используется строго микро-fade 150 мс вместо межтрекового `crossfadeDuration`.
- **Last Active Play Wins:** при реконнекте, если оба устройства начали играть локально в офлайне, побеждает устройство с более свежим `lastPlayActionAtMs`.
