import Testing
import Foundation
import os
@testable import YMCore

private final class MockAICreditsURLProtocol: URLProtocol, @unchecked Sendable {
    private static let handlerLock = OSAllocatedUnfairLock<(@Sendable (URLRequest) throws -> (HTTPURLResponse, Data))?>(
        initialState: nil
    )

    static func setHandler(_ handler: (@Sendable (URLRequest) throws -> (HTTPURLResponse, Data))?) {
        handlerLock.withLock { $0 = handler }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let handler = Self.handlerLock.withLock { $0 }
        guard let handler else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        do {
            let (response, data) = try handler(request)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}

@Suite("Track AI Generation Credits", .serialized)
struct TrackAICreditsTests {

    @Test("Parses official Russian and English Yandex AI disclosure levels accurately")
    func parsesOfficialAIDisclosures() {
        let possibleRU = YMAIGenerationStatus.parse(credits: [
            YMTrackCreditItem(title: "Исполнитель", value: "Demo Artist"),
            YMTrackCreditItem(title: "Использование ИИ", value: "Возможно, трек создан с использованием ИИ")
        ])
        #expect(possibleRU == .possible(detail: "Возможно, трек создан с использованием ИИ"))
        #expect(possibleRU.isAIGenerated == true)
        #expect(possibleRU.badgeText(compact: true) == "ИИ?")
        #expect(possibleRU.badgeText(compact: false) == "Возможно, ИИ")

        let partialRU = YMAIGenerationStatus.parse(credits: [
            YMTrackCreditItem(title: "Использование ИИ", value: "Трек частично создан с использованием ИИ")
        ])
        #expect(partialRU == .partial(detail: "Трек частично создан с использованием ИИ"))
        #expect(partialRU.isAIGenerated == true)
        #expect(partialRU.badgeText(compact: true) == "~ИИ")
        #expect(partialRU.badgeText(compact: false) == "Частично ИИ")

        let fullRU = YMAIGenerationStatus.parse(credits: [
            YMTrackCreditItem(title: "Использование ИИ", value: "Трек полностью создан с использованием ИИ")
        ])
        #expect(fullRU == .full(detail: "Трек полностью создан с использованием ИИ"))
        #expect(fullRU.isAIGenerated == true)
        #expect(fullRU.badgeText(compact: true) == "ИИ")
        #expect(fullRU.badgeText(compact: false) == "Создано ИИ")

        let possibleEN = YMAIGenerationStatus.parse(credits: [
            YMTrackCreditItem(title: "AI use", value: "The track may have been created with the help of AI")
        ])
        #expect(possibleEN == .possible(detail: "The track may have been created with the help of AI"))

        let customFuture = YMAIGenerationStatus.parse(credits: [
            YMTrackCreditItem(title: "Использование ИИ", value: "Синтезирован нейросетью")
        ])
        #expect(customFuture == .labeled(detail: "Синтезирован нейросетью"))
        #expect(customFuture.isAIGenerated == true)
    }

    @Test("Regular non-AI credits and empty sentinels resolve to unlabeled")
    func ignoresRegularCreditsAndNegativeSentinels() {
        let normal = YMAIGenerationStatus.parse(credits: [
            YMTrackCreditItem(title: "Исполнитель", value: "Poppy"),
            YMTrackCreditItem(title: "Автор музыки", value: "Moriah Rose Pereira"),
            YMTrackCreditItem(title: "Лейбл", value: "Sumerian Records")
        ])
        #expect(normal == .unlabeled)
        #expect(normal.isAIGenerated == false)
        #expect(normal.isResolved == true)

        let negative = YMAIGenerationStatus.parse(credits: [
            YMTrackCreditItem(title: "Использование ИИ", value: "нет")
        ])
        #expect(negative == .unlabeled)

        let highestSeverity = YMAIGenerationStatus.parse(credits: [
            YMTrackCreditItem(title: "Использование ИИ", value: "Возможно, трек создан с использованием ИИ"),
            YMTrackCreditItem(title: "AI use", value: "The track was completely created using AI")
        ])
        #expect(highestSeverity == .full(detail: "The track was completely created using AI"))
    }

    @Test("Disclaimer parser catches AI tags without false positives on 'ии' word endings")
    func parsesDisclaimersWithoutFalsePositives() {
        let benign = YMAIGenerationStatus.parse(disclaimers: [
            "explicit",
            "Ограничение аудиоверсии по информации правообладателя",
            "mainstream"
        ])
        #expect(benign == nil)

        let aiTag = YMAIGenerationStatus.parse(disclaimers: ["AI_GENERATED"])
        #expect(aiTag?.isAIGenerated == true)

        let aiPhrase = YMAIGenerationStatus.parse(disclaimers: ["Трек частично создан с использованием ИИ"])
        #expect(aiPhrase == .partial(detail: "Трек частично создан с использованием ИИ"))
    }

    @Test("YMNetworkClient fetches and decodes /tracks/{cleanId}/credits normalizing composite ID")
    func networkClientFetchesAndDecodesCredits() async throws {
        let requestedPaths = OSAllocatedUnfairLock<[String]>(initialState: [])

        MockAICreditsURLProtocol.setHandler { request in
            let url = request.url!
            requestedPaths.withLock { $0.append(url.path) }
            let json: String
            if url.path == "/tracks/143952612/credits" {
                json = """
                {
                  "invocationInfo": {"req-id": "1", "hostname": "h", "exec-duration-millis": 5},
                  "result": {
                    "credits": [
                      {"title": "Исполнитель", "value": "AI Artist"},
                      {"title": "Использование ИИ", "value": "Возможно, трек создан с использованием ИИ"}
                    ]
                  }
                }
                """
            } else {
                json = """
                {
                  "invocationInfo": {"req-id": "2", "hostname": "h", "exec-duration-millis": 3},
                  "result": {}
                }
                """
            }
            let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (response, Data(json.utf8))
        }
        defer { MockAICreditsURLProtocol.setHandler(nil) }

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockAICreditsURLProtocol.self]
        let session = URLSession(configuration: config)
        let client = YMNetworkClient(customSession: session)

        let aiCredits = try await client.fetchTrackCredits(trackId: "143952612:389100")
        let emptyCredits = try await client.fetchTrackCredits(trackId: "999")

        let paths = requestedPaths.withLock { $0 }
        #expect(paths == ["/tracks/143952612/credits", "/tracks/999/credits"])
        #expect(YMAIGenerationStatus.parse(credits: aiCredits) == .possible(detail: "Возможно, трек создан с использованием ИИ"))
        #expect(YMAIGenerationStatus.parse(credits: emptyCredits) == .unlabeled)
    }

    @Test("TrackAIMetadataStore normalizes IDs, deduplicates in-flight fetches, and updates observable state")
    @MainActor
    func storeDeduplicatesAndUpdatesPerTrackState() async {
        let fetchCount = OSAllocatedUnfairLock<Int>(initialState: 0)
        let store = TrackAIMetadataStore(
            maxCachedTracks: 20,
            maxConcurrentRequests: 2,
            initialShowAIBadges: true,
            userDefaults: nil,
            fetcher: { cleanId in
                fetchCount.withLock { $0 += 1 }
                try? await Task.sleep(nanoseconds: 25_000_000)
                if cleanId == "143952612" {
                    return [
                        YMTrackCreditItem(
                            title: "Использование ИИ",
                            value: "Трек полностью создан с использованием ИИ"
                        )
                    ]
                }
                return []
            }
        )

        let state = store.state(for: "143952612:111")
        #expect(state.status == .unknown)

        async let first = store.resolve(trackId: "143952612:111", priority: .high)
        async let second = store.resolve(trackId: "143952612:222", priority: .high)
        let (s1, s2) = await (first, second)

        #expect(s1 == .full(detail: "Трек полностью создан с использованием ИИ"))
        #expect(s2 == .full(detail: "Трек полностью создан с использованием ИИ"))
        #expect(state.status == .full(detail: "Трек полностью создан с использованием ИИ"))
        #expect(fetchCount.withLock { $0 } == 1)

        // Subsequent lookup hits cache without hitting fetcher again
        let cached = await store.resolve(trackId: "143952612")
        #expect(cached == .full(detail: "Трек полностью создан с использованием ИИ"))
        #expect(fetchCount.withLock { $0 } == 1)
    }

    @Test("Transient network failures remain unknown and recover after retry cooldown")
    @MainActor
    func transientFailureDoesNotPoisonCacheAndRecovers() async {
        let nowBox = OSAllocatedUnfairLock<Date>(initialState: Date(timeIntervalSince1970: 1_000_000))
        let shouldFail = OSAllocatedUnfairLock<Bool>(initialState: true)
        let fetchCalls = OSAllocatedUnfairLock<Int>(initialState: 0)

        let store = TrackAIMetadataStore(
            initialShowAIBadges: true,
            userDefaults: nil,
            clock: { nowBox.withLock { $0 } },
            fetcher: { _ in
                fetchCalls.withLock { $0 += 1 }
                if shouldFail.withLock({ $0 }) {
                    throw URLError(.timedOut)
                }
                return [
                    YMTrackCreditItem(
                        title: "Использование ИИ",
                        value: "Возможно, трек создан с использованием ИИ"
                    )
                ]
            }
        )

        let firstTry = await store.resolve(trackId: "555", priority: .high)
        #expect(firstTry == .unknown)
        #expect(store.state(for: "555").status == .unknown)
        #expect(fetchCalls.withLock { $0 } == 1)

        // Immediate retry within cooldown does not hammer backend
        shouldFail.withLock { $0 = false }
        let duringCooldown = await store.resolve(trackId: "555", priority: .high)
        #expect(duringCooldown == .unknown)
        #expect(fetchCalls.withLock { $0 } == 1)

        // After advancing past 20s cooldown, store retries and resolves
        nowBox.withLock { $0 = $0.addingTimeInterval(25) }
        let recovered = await store.resolve(trackId: "555", priority: .high)
        #expect(recovered == .possible(detail: "Возможно, трек создан с использованием ИИ"))
        #expect(store.state(for: "555").status == recovered)
        #expect(fetchCalls.withLock { $0 } == 2)
    }

    @Test("LRU cache eviction bounds memory and priority/disabled checks behave deterministically")
    @MainActor
    func lruEvictionAndDisabledBehavior() async {
        let fetchedIds = OSAllocatedUnfairLock<[String]>(initialState: [])

        let store = TrackAIMetadataStore(
            maxCachedTracks: 2,
            maxConcurrentRequests: 1,
            initialShowAIBadges: true,
            userDefaults: nil,
            fetcher: { id in
                fetchedIds.withLock { $0.append(id) }
                return [YMTrackCreditItem(title: "Использование ИИ", value: "Трек частично создан с использованием ИИ")]
            }
        )

        // Synthetic placeholders never fetch
        #expect(await store.resolve(trackId: "placeholder_1") == .unknown)
        #expect(await store.resolve(trackId: "spacer_top") == .unknown)
        #expect(fetchedIds.withLock { $0 }.isEmpty)

        _ = await store.resolve(trackId: "1")
        _ = await store.resolve(trackId: "2")
        // Touch "1" so "2" becomes LRU
        _ = await store.resolve(trackId: "1")
        // Insert "3" -> evicts "2" while preserving "1"
        _ = await store.resolve(trackId: "3")
        #expect(fetchedIds.withLock { $0 } == ["1", "2", "3"])

        _ = await store.resolve(trackId: "1") // cached
        #expect(fetchedIds.withLock { $0 } == ["1", "2", "3"])

        _ = await store.resolve(trackId: "2") // evicted earlier -> re-fetched
        #expect(fetchedIds.withLock { $0 } == ["1", "2", "3", "2"])

        // Disabling AI badges suppresses network lookups
        store.isShowingAIBadges = false
        let disabledResult = await store.resolve(trackId: "999")
        #expect(disabledResult == .unknown)
        #expect(fetchedIds.withLock { $0 } == ["1", "2", "3", "2"])
    }
}
