import Foundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
#if canImport(AppKit)
import AppKit
#endif

/// Manages bidirectional FlowSync v2.1 asset transfer (JPEG covers & LRC/Plain lyrics):
/// - Sender-side local lookup, 4s network fallback, ImageIO JPEG downscaling/recompression
/// - Requester-side in-flight deduplication, 5-minute negative cache (excluding `BUSY_HANDOFF`),
///   1-cover / 1-lyrics concurrency caps, and 15 MB LRU disk/memory cache.
public actor FlowSyncAssetManager {
    public struct CacheKey: Hashable, Sendable {
        public let kind: FlowSyncAssetKind
        public let trackId: String
        public let coverUri: String

        public init(kind: FlowSyncAssetKind, trackId: String, coverUri: String?) {
            self.kind = kind
            self.trackId = OfflineTrackID.clean(trackId)
            self.coverUri = Self.normalizeCoverUri(coverUri)
        }

        public static func normalizeCoverUri(_ rawUri: String?) -> String {
            let trimmed = (rawUri ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return "" }
            var body = trimmed
            for prefix in ["https://", "http://", "//"] {
                if body.hasPrefix(prefix) {
                    body = String(body.dropFirst(prefix.count))
                    break
                }
            }
            if body.lowercased().contains("avatars."),
               let range = body.range(of: #"/\d+x\d+(?:_[a-zA-Z0-9]+)?$"#, options: .regularExpression) {
                body.replaceSubrange(range, with: "/%%")
            }
            return body
        }
    }

    public enum AssetFetchOutcome: Sendable, Equatable {
        case data(Data)
        case text(String)
        case failed(reason: String)
    }

    private struct NotFoundEntry {
        let expiresAtUptime: TimeInterval
    }

    private struct PendingRequest {
        let key: CacheKey
        let kind: FlowSyncAssetKind
        let continuation: CheckedContinuation<AssetFetchOutcome, Never>
    }

    private let cacheDir: URL
    private let maxDiskBytes: Int
    private let notFoundTtlSeconds: TimeInterval
    private let uptimeProvider: @Sendable () -> TimeInterval

    private var memoryCoverCache: [CacheKey: Data] = [:]
    private var memoryLyricsCache: [CacheKey: String] = [:]
    private var lruOrder: [String] = []
    private var notFoundCache: [CacheKey: NotFoundEntry] = [:]

    private var inFlightTasks: [CacheKey: Task<AssetFetchOutcome, Never>] = [:]
    private var pendingByRequestId: [String: PendingRequest] = [:]
    private var activeCoverKey: CacheKey?
    private var activeLyricsKey: CacheKey?

    public var requestSender: (@Sendable (AssetRequestPayload) async -> Bool)?

    public init(
        cacheDir: URL? = nil,
        maxDiskBytes: Int = 15 * 1024 * 1024,
        notFoundTtlSeconds: TimeInterval = 300.0,
        uptimeProvider: @escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    ) {
        if let cacheDir {
            self.cacheDir = cacheDir
        } else {
            let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
                ?? FileManager.default.temporaryDirectory
            self.cacheDir = base.appendingPathComponent("flowsync_peer_assets", isDirectory: true)
        }
        self.maxDiskBytes = maxDiskBytes
        self.notFoundTtlSeconds = notFoundTtlSeconds
        self.uptimeProvider = uptimeProvider
        try? FileManager.default.createDirectory(at: self.cacheDir, withIntermediateDirectories: true)
    }

    public func setRequestSender(_ sender: (@Sendable (AssetRequestPayload) async -> Bool)?) {
        self.requestSender = sender
    }

    // MARK: - Requester API

    public func fetchCoverFromPeer(
        trackId: String,
        coverUri: String?,
        preferL2cap: Bool,
        maxDimensionPx: Int = 320
    ) async -> Data? {
        let key = CacheKey(kind: .cover, trackId: trackId, coverUri: coverUri)
        if let cached = cachedCoverData(for: key) {
            return cached
        }
        if case .data(let bytes) = await fetchAsset(
            key: key,
            maxDimensionPx: maxDimensionPx,
            preferL2cap: preferL2cap
        ) {
            return bytes
        }
        return nil
    }

    public func fetchLyricsFromPeer(
        trackId: String,
        wantLrc: Bool,
        preferL2cap: Bool
    ) async -> String? {
        let kind: FlowSyncAssetKind = wantLrc ? .lyricsLrc : .lyricsPlain
        let key = CacheKey(kind: kind, trackId: trackId, coverUri: nil)
        if let cached = cachedLyricsText(for: key) {
            return cached
        }
        if case .text(let txt) = await fetchAsset(
            key: key,
            maxDimensionPx: nil,
            preferL2cap: preferL2cap
        ) {
            return txt
        }
        return nil
    }

    public func cancelStaleCoverRequests(exceptTrackId: String?) {
        let cleanKeep = exceptTrackId.map { OfflineTrackID.clean($0) }
        for (key, task) in inFlightTasks where (key.kind == .cover || key.kind == .coverThumb) {
            if cleanKeep == nil || key.trackId != cleanKeep {
                task.cancel()
                inFlightTasks.removeValue(forKey: key)
            }
        }
    }

    private func fetchAsset(
        key: CacheKey,
        maxDimensionPx: Int?,
        preferL2cap: Bool
    ) async -> AssetFetchOutcome {
        let now = uptimeProvider()
        if let nf = notFoundCache[key] {
            if nf.expiresAtUptime > now {
                return .failed(reason: "NOT_FOUND_CACHED")
            }
            notFoundCache.removeValue(forKey: key)
        }

        if let existingTask = inFlightTasks[key] {
            return await existingTask.value
        }

        // Concurrency cap: max 1 active cover and 1 active lyrics request
        if key.kind == .cover || key.kind == .coverThumb {
            if let prevKey = activeCoverKey, prevKey != key, let prevTask = inFlightTasks[prevKey] {
                prevTask.cancel()
                inFlightTasks.removeValue(forKey: prevKey)
            }
            activeCoverKey = key
        } else {
            if let prevKey = activeLyricsKey, prevKey != key, let prevTask = inFlightTasks[prevKey] {
                prevTask.cancel()
                inFlightTasks.removeValue(forKey: prevKey)
            }
            activeLyricsKey = key
        }

        let reqId = UUID().uuidString
        let payload = AssetRequestPayload(
            requestId: reqId,
            kind: key.kind,
            trackId: key.trackId,
            coverUri: key.coverUri.isEmpty ? nil : key.coverUri,
            maxDimensionPx: maxDimensionPx,
            preferL2cap: preferL2cap
        )

        let task = Task<AssetFetchOutcome, Never> { [weak self] in
            guard let self else { return .failed(reason: "DEALLOCATED") }
            return await self.performSingleRequest(key: key, payload: payload)
        }
        inFlightTasks[key] = task
        let result = await task.value
        inFlightTasks.removeValue(forKey: key)
        return result
    }

    private func performSingleRequest(key: CacheKey, payload: AssetRequestPayload) async -> AssetFetchOutcome {
        guard let sender = requestSender else {
            return .failed(reason: "NO_SENDER")
        }

        let timeoutTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(15))
            await self?.resolvePending(requestId: payload.requestId, outcome: .failed(reason: "TIMEOUT"))
        }

        let outcome = await withTaskCancellationHandler {
            await withCheckedContinuation { (cont: CheckedContinuation<AssetFetchOutcome, Never>) in
                pendingByRequestId[payload.requestId] = PendingRequest(
                    key: key,
                    kind: key.kind,
                    continuation: cont
                )
                Task { [weak self] in
                    let sent = await sender(payload)
                    if !sent {
                        await self?.resolvePending(requestId: payload.requestId, outcome: .failed(reason: "SEND_FAILED"))
                    }
                }
            }
        } onCancel: {
            Task { [weak self] in
                await self?.resolvePending(requestId: payload.requestId, outcome: .failed(reason: "CANCELLED"))
            }
        }

        timeoutTask.cancel()
        return outcome
    }

    // MARK: - Incoming Responses (GATT/LAN + L2CAP)

    public func handleIncomingAssetResponse(_ response: AssetResponsePayload) {
        if !response.found {
            let reason = response.errorReason ?? "NOT_FOUND"
            if reason == "NOT_FOUND" {
                let key = CacheKey(kind: response.kind, trackId: response.trackId, coverUri: response.coverUri)
                notFoundCache[key] = NotFoundEntry(expiresAtUptime: uptimeProvider() + notFoundTtlSeconds)
            }
            resolvePending(requestId: response.requestId, outcome: .failed(reason: reason))
            return
        }

        if response.deliveredViaL2cap {
            // Binary bytes arrive on L2CAP stream; do not resolve early unless bytes already arrived.
            return
        }

        if let text = response.textContent, !text.isEmpty {
            let key = CacheKey(kind: response.kind, trackId: response.trackId, coverUri: response.coverUri)
            storeLyricsText(text, for: key)
            resolvePending(requestId: response.requestId, outcome: .text(text))
            return
        }

        if let b64 = response.dataBase64, let data = Data(base64Encoded: b64), !data.isEmpty {
            let key = CacheKey(kind: response.kind, trackId: response.trackId, coverUri: response.coverUri)
            storeCoverData(data, for: key)
            resolvePending(requestId: response.requestId, outcome: .data(data))
            return
        }

        resolvePending(requestId: response.requestId, outcome: .failed(reason: "EMPTY_PAYLOAD"))
    }

    public func handleIncomingL2capAsset(meta: L2capAssetMeta, data: Data) {
        let key = CacheKey(kind: meta.kind, trackId: meta.trackId, coverUri: meta.coverUri)
        if meta.kind == .lyricsLrc || meta.kind == .lyricsPlain {
            guard let text = String(data: data, encoding: .utf8), !text.isEmpty else {
                resolvePending(requestId: meta.requestId, outcome: .failed(reason: "INVALID_UTF8"))
                return
            }
            storeLyricsText(text, for: key)
            resolvePending(requestId: meta.requestId, outcome: .text(text))
        } else {
            guard !data.isEmpty else {
                resolvePending(requestId: meta.requestId, outcome: .failed(reason: "EMPTY_DATA"))
                return
            }
            storeCoverData(data, for: key)
            resolvePending(requestId: meta.requestId, outcome: .data(data))
        }
    }

    public func handleIncomingL2capError(requestId: String, reason: String) {
        if reason == "NOT_FOUND", let pending = pendingByRequestId[requestId] {
            notFoundCache[pending.key] = NotFoundEntry(expiresAtUptime: uptimeProvider() + notFoundTtlSeconds)
        }
        resolvePending(requestId: requestId, outcome: .failed(reason: reason))
    }

    private func resolvePending(requestId: String, outcome: AssetFetchOutcome) {
        guard let pending = pendingByRequestId.removeValue(forKey: requestId) else { return }
        pending.continuation.resume(returning: outcome)
    }

    // MARK: - Sender-Side Preparation

    public enum AssetTransferChannel: Sendable {
        case lan
        case bleL2cap
        case bleGatt
    }

    public struct PreparedCover: Sendable {
        public let jpegData: Data
        public let mimeType: String
    }

    public func prepareCoverForRequest(
        _ request: AssetRequestPayload,
        isBleWithoutL2cap: Bool
    ) async -> PreparedCover? {
        await prepareCoverForRequest(
            request,
            channel: isBleWithoutL2cap ? .bleGatt : .bleL2cap
        )
    }

    public func prepareCoverForRequest(
        _ request: AssetRequestPayload,
        channel: AssetTransferChannel,
        sourceDataOverride: Data? = nil
    ) async -> PreparedCover? {
        guard let coverUri = request.coverUri, !coverUri.isEmpty else { return nil }

        // 1. Local RAM / Offline / Network (4s timeout)
        let canonicalUri = CacheKey.normalizeCoverUri(coverUri)
        var sourceData: Data? = sourceDataOverride
        if sourceData == nil {
            sourceData = await OfflineStorageStore.shared.localCoverData(for: canonicalUri)
        }
        if sourceData == nil && canonicalUri != coverUri {
            sourceData = await OfflineStorageStore.shared.localCoverData(for: coverUri)
        }
        if sourceData == nil {
            sourceData = await MainActor.run { () -> Data? in
                let img = ImagePipeline.shared.cachedImage(for: canonicalUri, size: .large)
                    ?? ImagePipeline.shared.cachedImage(for: canonicalUri, size: .artwork)
                    ?? ImagePipeline.shared.cachedImage(for: canonicalUri, size: .medium)
                    ?? ImagePipeline.shared.cachedImage(for: canonicalUri, size: .small)
                    ?? ImagePipeline.shared.cachedImage(for: coverUri, size: .large)
                    ?? ImagePipeline.shared.cachedImage(for: coverUri, size: .artwork)
                return img?.tiffRepresentation
            }
        }
        if sourceData == nil {
            let networkSize: YMCoverSize = (channel == .lan && request.kind != .coverThumb) ? .large : .artwork
            sourceData = await fetchCoverDataFromNetworkWithTimeout(
                coverUri: canonicalUri.isEmpty ? coverUri : canonicalUri,
                size: networkSize,
                timeoutSeconds: 4.0
            )
        }
        guard let raw = sourceData else { return nil }

        if channel == .lan && request.kind != .coverThumb {
            let maxLanBytes = 512 * 1024
            if let directMime = Self.directPassthroughMimeType(for: raw), raw.count <= maxLanBytes {
                return PreparedCover(jpegData: raw, mimeType: directMime)
            }
            let lanMaxDim = max(request.maxDimensionPx ?? 600, 600)
            if let jpeg = Self.encodeResizedJpeg(data: raw, maxDimension: lanMaxDim, quality: 0.92),
               jpeg.count <= maxLanBytes {
                return PreparedCover(jpegData: jpeg, mimeType: "image/jpeg")
            }
            if let jpeg2 = Self.encodeResizedJpeg(data: raw, maxDimension: lanMaxDim, quality: 0.80),
               jpeg2.count <= maxLanBytes {
                return PreparedCover(jpegData: jpeg2, mimeType: "image/jpeg")
            }
            return nil
        }

        let isBleGatt = (channel == .bleGatt)
        let maxDim: Int
        let maxBytes: Int
        let initialQuality: CGFloat
        if request.kind == .coverThumb {
            maxDim = 96
            maxBytes = 6 * 1024
            initialQuality = 0.65
        } else if isBleGatt {
            maxDim = min(request.maxDimensionPx ?? 192, 192)
            maxBytes = 14 * 1024
            initialQuality = 0.65
        } else {
            maxDim = min(request.maxDimensionPx ?? 320, 320)
            maxBytes = 48 * 1024
            initialQuality = 0.78
        }

        if let jpeg = Self.encodeResizedJpeg(data: raw, maxDimension: maxDim, quality: initialQuality),
           jpeg.count <= maxBytes {
            return PreparedCover(jpegData: jpeg, mimeType: "image/jpeg")
        }

        let fallbackQuality: CGFloat = isBleGatt ? 0.50 : 0.62
        if let jpeg2 = Self.encodeResizedJpeg(data: raw, maxDimension: maxDim, quality: fallbackQuality),
           jpeg2.count <= maxBytes {
            return PreparedCover(jpegData: jpeg2, mimeType: "image/jpeg")
        }

        let smallerDim = request.kind == .coverThumb ? 72 : (isBleGatt ? 160 : 256)
        if let jpeg3 = Self.encodeResizedJpeg(data: raw, maxDimension: smallerDim, quality: fallbackQuality),
           jpeg3.count <= maxBytes {
            return PreparedCover(jpegData: jpeg3, mimeType: "image/jpeg")
        }
        return nil
    }

    private static func directPassthroughMimeType(for data: Data) -> String? {
        guard data.count >= 4 else { return nil }
        let bytes = [UInt8](data.prefix(4))
        if bytes[0] == 0xFF && bytes[1] == 0xD8 && bytes[2] == 0xFF {
            return "image/jpeg"
        }
        if bytes[0] == 0x89 && bytes[1] == 0x50 && bytes[2] == 0x4E && bytes[3] == 0x47 {
            return "image/png"
        }
        return nil
    }

    public func prepareLyricsForRequest(_ request: AssetRequestPayload) async -> String? {
        let cleanId = OfflineTrackID.clean(request.trackId)
        let offline = await OfflineStorageStore.shared.loadLyrics(for: cleanId)
        switch request.kind {
        case .lyricsLrc:
            if let lrc = offline?.lrc, !lrc.isEmpty {
                return lrc
            }
            return try? await YMNetworkClient.shared.fetchTrackLyricsRawLRC(trackId: cleanId, allowPeerFallback: false)
        case .lyricsPlain:
            if let plain = offline?.plain, !plain.isEmpty {
                return plain
            }
            let supp = try? await YMNetworkClient.shared.fetchTrackSupplement(trackId: cleanId, allowPeerFallback: false)
            return supp?.lyrics?.fullLyrics ?? supp?.lyrics?.lyrics
        case .cover, .coverThumb:
            return nil
        }
    }

    private func fetchCoverDataFromNetworkWithTimeout(
        coverUri: String,
        size: YMCoverSize = .artwork,
        timeoutSeconds: TimeInterval
    ) async -> Data? {
        guard let url = YMCoverURLBuilder.buildURL(from: coverUri, size: size) else { return nil }
        return await withTaskGroup(of: Data?.self) { group in
            group.addTask {
                var req = URLRequest(url: url)
                req.timeoutInterval = timeoutSeconds
                guard let (data, resp) = try? await URLSession.shared.data(for: req),
                      let http = resp as? HTTPURLResponse,
                      (200...299).contains(http.statusCode),
                      !data.isEmpty else {
                    return nil
                }
                return data
            }
            group.addTask {
                try? await Task.sleep(for: .seconds(timeoutSeconds))
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
    }

    public static func encodeResizedJpeg(data: Data, maxDimension: Int, quality: CGFloat) -> Data? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: max(16, maxDimension)
        ]
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            return nil
        }
        let mutableData = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(
            mutableData,
            UTType.jpeg.identifier as CFString,
            1,
            nil
        ) else {
            return nil
        }
        let destOpts: [CFString: Any] = [
            kCGImageDestinationLossyCompressionQuality: quality
        ]
        CGImageDestinationAddImage(dest, cgImage, destOpts as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return mutableData as Data
    }

    // MARK: - Bounded LRU Disk & Memory Cache

    private func diskFileName(for key: CacheKey) -> String {
        let raw = "\(key.kind.rawValue)_\(key.trackId)_\(key.coverUri)"
        let safe = raw.replacingOccurrences(of: "[^a-zA-Z0-9._-]", with: "_", options: .regularExpression)
        return String(safe.prefix(120))
    }

    private func cachedCoverData(for key: CacheKey) -> Data? {
        if let mem = memoryCoverCache[key] { return mem }
        let file = cacheDir.appendingPathComponent(diskFileName(for: key) + ".jpg")
        if let disk = try? Data(contentsOf: file), !disk.isEmpty {
            memoryCoverCache[key] = disk
            touchLru(fileName: file.lastPathComponent)
            return disk
        }
        return nil
    }

    private func cachedLyricsText(for key: CacheKey) -> String? {
        if let mem = memoryLyricsCache[key] { return mem }
        let file = cacheDir.appendingPathComponent(diskFileName(for: key) + ".txt")
        if let disk = try? String(contentsOf: file, encoding: .utf8), !disk.isEmpty {
            memoryLyricsCache[key] = disk
            touchLru(fileName: file.lastPathComponent)
            return disk
        }
        return nil
    }

    private func storeCoverData(_ data: Data, for key: CacheKey) {
        memoryCoverCache[key] = data
        if memoryCoverCache.count > 150, let firstKey = memoryCoverCache.keys.first {
            memoryCoverCache.removeValue(forKey: firstKey)
        }
        let file = cacheDir.appendingPathComponent(diskFileName(for: key) + ".jpg")
        try? data.write(to: file, options: .atomic)
        touchLru(fileName: file.lastPathComponent)
        enforceDiskBudget()
    }

    private func storeLyricsText(_ text: String, for key: CacheKey) {
        memoryLyricsCache[key] = text
        if memoryLyricsCache.count > 50, let firstKey = memoryLyricsCache.keys.first {
            memoryLyricsCache.removeValue(forKey: firstKey)
        }
        let file = cacheDir.appendingPathComponent(diskFileName(for: key) + ".txt")
        try? text.write(to: file, atomically: true, encoding: .utf8)
        touchLru(fileName: file.lastPathComponent)
        enforceDiskBudget()
    }

    private func touchLru(fileName: String) {
        lruOrder.removeAll { $0 == fileName }
        lruOrder.append(fileName)
    }

    private func enforceDiskBudget() {
        let fm = FileManager.default
        guard let urls = try? fm.contentsOfDirectory(
            at: cacheDir,
            includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else { return }

        var totalBytes = 0
        var entries: [(url: URL, size: Int, date: Date)] = []
        for url in urls {
            let values = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
            let size = values?.fileSize ?? 0
            let date = values?.contentModificationDate ?? .distantPast
            totalBytes += size
            entries.append((url, size, date))
        }
        guard totalBytes > maxDiskBytes else { return }

        entries.sort { $0.date < $1.date }
        for entry in entries {
            guard totalBytes > maxDiskBytes else { break }
            try? fm.removeItem(at: entry.url)
            totalBytes -= entry.size
        }
    }
}
