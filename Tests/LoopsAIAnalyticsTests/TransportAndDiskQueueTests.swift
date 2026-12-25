import XCTest
@testable import LoopsAIAnalytics

private final class StubServer: URLProtocol {
    enum Reply {
        case status(Int)
        case offline
    }

    private static let lock = NSLock()
    private static var replies: [Reply] = []
    private static var received: [Data] = []

    static var bodies: [Data] {
        lock.lock()
        defer { lock.unlock() }
        return received
    }

    /// The last reply repeats once the script is exhausted.
    static func script(_ script: [Reply]) {
        lock.lock()
        defer { lock.unlock() }
        replies = script
        received = []
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        var body = request.httpBody ?? Data()
        if let stream = request.httpBodyStream {
            stream.open()
            var buffer = [UInt8](repeating: 0, count: 16 * 1024)
            while case let read = stream.read(&buffer, maxLength: buffer.count), read > 0 {
                body.append(buffer, count: read)
            }
            stream.close()
        }
        Self.lock.lock()
        Self.received.append(body)
        let reply = Self.replies.count > 1 ? Self.replies.removeFirst() : (Self.replies.first ?? .status(200))
        Self.lock.unlock()

        switch reply {
        case let .status(code):
            let response = HTTPURLResponse(url: request.url!, statusCode: code, httpVersion: nil, headerFields: nil)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocolDidFinishLoading(self)
        case .offline:
            client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
        }
    }
}

final class TransportAndDiskQueueTests: XCTestCase {
    private var fileURL: URL!
    private var transports: [Transport] = []

    override func setUp() {
        super.setUp()
        fileURL = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
            .appendingPathComponent("queue.jsonl")
        StubServer.script([.status(200)])
    }

    override func tearDown() {
        transports.forEach { $0.cancelAll() }
        transports = []
        try? FileManager.default.removeItem(at: fileURL.deletingLastPathComponent())
        super.tearDown()
    }

    // MARK: - Helpers

    private func makeTransport(
        retryDelays: [TimeInterval] = [60],
        flushInterval: TimeInterval = 60,
        queue: DiskQueue? = nil
    ) -> Transport {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubServer.self]
        let transport = Transport(
            apiBaseURL: URL(string: "https://ingest.test")!,
            isRevoked: { false },
            session: URLSession(configuration: configuration),
            retryDelays: retryDelays,
            diskQueue: queue ?? DiskQueue(fileURL: fileURL),
            flushInterval: flushInterval
        )
        transports.append(transport)
        return transport
    }

    private func event(_ name: String, id: String = UUID().uuidString, padding: Int = 0) -> [String: Any] {
        ["name": name, "event_id": id, "properties": ["pad": String(repeating: "x", count: padding)]]
    }

    private func data(_ name: String, id: String = UUID().uuidString, padding: Int = 0) -> Data {
        try! JSONSerialization.data(withJSONObject: event(name, id: id, padding: padding))
    }

    private var storedCount: Int { DiskQueue(fileURL: fileURL).count }

    private func ids(in body: Data) -> [String] {
        let json = try? JSONSerialization.jsonObject(with: body)
        let events = (json as? [[String: Any]]) ?? (json as? [String: Any]).map { [$0] } ?? []
        return events.compactMap { $0["event_id"] as? String }
    }

    private func waitUntil(
        _ condition: () -> Bool,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        let deadline = Date().addingTimeInterval(3)
        while !condition(), Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.01))
        }
        XCTAssertTrue(condition(), "condition not met", file: file, line: line)
    }

    private func settle() {
        RunLoop.current.run(until: Date().addingTimeInterval(0.25))
    }

    // MARK: - Batching

    func testSingleEventIsSentAsObject() {
        let transport = makeTransport()
        transport.post(event("screen_view", id: "a"))
        transport.flush()

        waitUntil { StubServer.bodies.count == 1 && self.storedCount == 0 }
        XCTAssertEqual(StubServer.bodies[0].first, UInt8(ascii: "{"))
        XCTAssertEqual(ids(in: StubServer.bodies[0]), ["a"])
    }

    func testBacklogIsSentAsOrderedArraysOfAtMostTwenty() {
        let queue = DiskQueue(fileURL: fileURL)
        (0..<45).forEach { queue.enqueue(data("screen_view", id: "\($0)"), eventName: "screen_view") }
        makeTransport(queue: queue).flush()

        waitUntil { StubServer.bodies.count == 3 && queue.isEmpty }
        XCTAssertEqual(StubServer.bodies.map { ids(in: $0).count }, [20, 20, 5])
        XCTAssertEqual(StubServer.bodies.flatMap { ids(in: $0) }, (0..<45).map(String.init))
        XCTAssertEqual(StubServer.bodies[0].first, UInt8(ascii: "["))
    }

    func testBatchesSplitAtByteCap() {
        let queue = DiskQueue(fileURL: fileURL)
        (0..<5).forEach { _ in queue.enqueue(data("screen_view", padding: 20_000), eventName: "screen_view") }
        makeTransport(queue: queue).flush()

        waitUntil { queue.isEmpty }
        XCTAssertEqual(StubServer.bodies.map { ids(in: $0).count }, [3, 2])
        XCTAssertTrue(StubServer.bodies.allSatisfy { $0.count <= Transport.maxBatchBytes })
    }

    func testPeekBatchCountsArrayOverhead() {
        let queue = DiskQueue(fileURL: fileURL)
        let line = data("screen_view")
        queue.enqueue(line, eventName: "screen_view")
        queue.enqueue(line, eventName: "screen_view")

        XCTAssertEqual(queue.peekBatch(maxCount: 20, maxBytes: line.count * 2 + 3).count, 2)
        XCTAssertEqual(queue.peekBatch(maxCount: 20, maxBytes: line.count * 2 + 2).count, 1)
    }

    func testTwentiethEventTriggersSend() {
        let transport = makeTransport()
        (0..<19).forEach { _ in transport.post(event("screen_view")) }
        settle()
        XCTAssertTrue(StubServer.bodies.isEmpty)

        transport.post(event("screen_view"))
        waitUntil { StubServer.bodies.count == 1 }
        XCTAssertEqual(ids(in: StubServer.bodies[0]).count, 20)
    }

    func testFlushIntervalSendsPendingEvents() {
        makeTransport(flushInterval: 0.05).post(event("screen_view"))
        waitUntil { StubServer.bodies.count == 1 && self.storedCount == 0 }
    }

    func testPurchaseAndCheckoutFlushImmediately() {
        let transport = makeTransport()
        transport.post(event("screen_view", id: "view"))
        settle()
        XCTAssertTrue(StubServer.bodies.isEmpty)

        transport.post(event("purchase_completed", id: "purchase"))
        waitUntil { StubServer.bodies.count == 1 && self.storedCount == 0 }
        XCTAssertEqual(ids(in: StubServer.bodies[0]), ["view", "purchase"])

        transport.post(event("begin_checkout", id: "checkout"))
        waitUntil { StubServer.bodies.count == 2 }
        XCTAssertEqual(ids(in: StubServer.bodies[1]), ["checkout"])
    }

    // MARK: - Persistence

    func testUnsentEventsReplayAfterRestart() {
        StubServer.script([.offline])
        let first = makeTransport()
        first.post(event("purchase_completed", id: "order"))
        waitUntil { StubServer.bodies.count == 1 }
        first.cancelAll()
        XCTAssertEqual(storedCount, 1)

        StubServer.script([.status(200)])
        makeTransport().flush()
        waitUntil { StubServer.bodies.count == 1 && self.storedCount == 0 }
        XCTAssertEqual(ids(in: StubServer.bodies[0]), ["order"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: fileURL.path))
    }

    func testMalformedLinesAreSkipped() throws {
        try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        var contents = data("screen_view", id: "a")
        contents.append(Data("\n\nnot json\n[1,2]\n{\"name\":\n".utf8))
        contents.append(data("purchase_completed", id: "b"))
        try contents.write(to: fileURL)

        let queue = DiskQueue(fileURL: fileURL)
        XCTAssertEqual(queue.peekBatch(maxCount: 20, maxBytes: 4096).flatMap { ids(in: $0) }, ["a", "b"])
    }

    func testEventCapDropsOldestNonCommerceFirst() {
        let queue = DiskQueue(fileURL: fileURL, maxEvents: 3)
        for (name, id) in [("purchase_completed", "p"), ("screen_view", "v1"), ("add_to_cart", "c"),
                           ("screen_view", "v2"), ("begin_checkout", "b")] {
            queue.enqueue(data(name, id: id), eventName: name)
        }
        XCTAssertEqual(queue.peekBatch(maxCount: 20, maxBytes: 4096).flatMap { ids(in: $0) }, ["p", "c", "b"])

        queue.enqueue(data("add_to_cart", id: "c2"), eventName: "add_to_cart")
        let reloaded = DiskQueue(fileURL: fileURL, maxEvents: 3)
        XCTAssertEqual(reloaded.peekBatch(maxCount: 20, maxBytes: 4096).flatMap { ids(in: $0) }, ["c", "b", "c2"])
    }

    func testByteCapDropsNonCommerceBeforePurchase() {
        let queue = DiskQueue(fileURL: fileURL, maxTotalBytes: 2_500)
        queue.enqueue(data("purchase_completed", id: "p", padding: 1_000), eventName: "purchase_completed")
        queue.enqueue(data("screen_view", id: "v1", padding: 1_000), eventName: "screen_view")
        queue.enqueue(data("screen_view", id: "v2", padding: 1_000), eventName: "screen_view")

        XCTAssertEqual(queue.peekBatch(maxCount: 20, maxBytes: 8192).count, 2)
        XCTAssertEqual(ids(in: queue.peekBatch(maxCount: 1, maxBytes: 8192)[0]), ["p"])
    }

    func testRemoveAfterEvictionKeepsUnsentEvents() {
        let queue = DiskQueue(fileURL: fileURL, maxEvents: 2)
        queue.enqueue(data("screen_view", id: "a"), eventName: "screen_view")
        queue.enqueue(data("screen_view", id: "b"), eventName: "screen_view")
        let inFlight = queue.peekBatch(maxCount: 20, maxBytes: 4096)
        queue.enqueue(data("screen_view", id: "c"), eventName: "screen_view")
        queue.remove(inFlight)

        XCTAssertEqual(queue.peekBatch(maxCount: 20, maxBytes: 4096).flatMap { ids(in: $0) }, ["c"])
    }

    func testQueueIsExcludedFromBackup() throws {
        DiskQueue(fileURL: fileURL).enqueue(data("screen_view"), eventName: "screen_view")
        let values = try URL(fileURLWithPath: fileURL.path).resourceValues(forKeys: [.isExcludedFromBackupKey])
        XCTAssertEqual(values.isExcludedFromBackup, true)
    }

    // MARK: - Responses

    func testClientErrorDropsBatch() {
        StubServer.script([.status(400)])
        makeTransport(retryDelays: [0.01]).post(event("purchase_completed"))

        waitUntil { StubServer.bodies.count == 1 && self.storedCount == 0 }
        settle()
        XCTAssertEqual(StubServer.bodies.count, 1)
    }

    func testTransientFailuresKeepEventsAndRetrySameEvent() {
        for failure in [StubServer.Reply.status(429), .status(500), .offline] {
            StubServer.script([failure, .status(200)])
            let transport = makeTransport(retryDelays: [0.3])
            transport.post(event("purchase_completed", id: "order"))

            waitUntil { StubServer.bodies.count == 1 }
            XCTAssertEqual(storedCount, 1)
            waitUntil { StubServer.bodies.count == 2 && self.storedCount == 0 }
            XCTAssertEqual(StubServer.bodies.flatMap { ids(in: $0) }, ["order", "order"])
            transport.cancelAll()
        }
    }

    func testRetriesStopAfterLastDelayUntilNextFlush() {
        StubServer.script([.status(503)])
        let transport = makeTransport(retryDelays: [0.01, 0.01])
        transport.post(event("purchase_completed"))

        waitUntil { StubServer.bodies.count == 3 }
        settle()
        XCTAssertEqual(StubServer.bodies.count, 3)
        XCTAssertEqual(storedCount, 1)

        StubServer.script([.status(200)])
        transport.flush()
        waitUntil { self.storedCount == 0 }
    }

    // MARK: - Consent and teardown

    func testCancelKeepsQueueAndClearWipesIt() {
        let transport = makeTransport()
        transport.post(event("screen_view"))
        transport.cancelAll()
        XCTAssertEqual(storedCount, 1)

        transport.clearPersistedQueue()
        XCTAssertFalse(FileManager.default.fileExists(atPath: fileURL.path))
    }

    private func makeCore(_ transport: Transport) -> LoopsAIAnalytics.Core {
        LoopsAIAnalytics.Core(
            config: LoopsAIAnalyticsConfig(
                agentId: "agent-queue", apiBaseURL: URL(string: "https://ingest.test")!, consentGiven: true
            ),
            store: IdentityStore(defaults: freshDefaults()),
            transport: transport
        )
    }

    func testCoreStartReplaysPersistedEvents() {
        DiskQueue(fileURL: fileURL).enqueue(data("purchase_completed", id: "order"), eventName: "purchase_completed")
        let core = makeCore(makeTransport())
        core.start()

        waitUntil { StubServer.bodies.flatMap { self.ids(in: $0) }.contains("order") }
        core.shutdown()
    }

    func testShutdownPreservesQueueAndStopWipesIt() {
        StubServer.script([.offline])
        let shutdownCore = makeCore(makeTransport())
        shutdownCore.start()
        shutdownCore.transport.post(event("screen_view"))
        shutdownCore.shutdown()
        XCTAssertGreaterThan(storedCount, 0)

        let stoppedCore = makeCore(makeTransport())
        stoppedCore.start()
        stoppedCore.stop()
        XCTAssertFalse(FileManager.default.fileExists(atPath: fileURL.path))
    }

    private let ingest = URL(string: "https://ingest.test")!

    func testRevokeWithoutLiveCoreWipesPersistedQueues() {
        LoopsAIAnalytics.reset()
        DiskQueue(agentId: "agent-revoked", endpoint: ingest).enqueue(data("screen_view"), eventName: "screen_view")
        XCTAssertEqual(DiskQueue(agentId: "agent-revoked", endpoint: ingest).count, 1)

        LoopsAIAnalytics.setConsent(false)

        XCTAssertTrue(DiskQueue(agentId: "agent-revoked", endpoint: ingest).isEmpty)
        LoopsAIAnalytics.reset()
    }

    func testRemoteDenialWipesOnlyTheEvaluatedAgent() {
        LoopsAIAnalytics.reset()
        addTeardownBlock {
            LoopsAIAnalytics.reset()
            DiskQueue.removeAllPersisted()
        }
        let other = URL(string: "https://other.test")!
        for (agent, endpoint) in [("shop", ingest), ("shop", other), ("shop_b", ingest)] {
            DiskQueue(agentId: agent, endpoint: endpoint).enqueue(data("purchase_completed"), eventName: "purchase_completed")
        }
        LoopsAIAnalytics.configure(LoopsAIAnalyticsConfig(agentId: "shop", apiBaseURL: ingest, consentGiven: false))

        LoopsAIAnalytics.applyRemoteConsent(false)

        XCTAssertTrue(DiskQueue(agentId: "shop", endpoint: ingest).isEmpty)
        XCTAssertTrue(DiskQueue(agentId: "shop", endpoint: other).isEmpty)
        XCTAssertEqual(DiskQueue(agentId: "shop_b", endpoint: ingest).count, 1)
    }

    private func configureUndecided(consentGiven: Bool) -> String? {
        LoopsAIAnalytics.reset()
        addTeardownBlock {
            LoopsAIAnalytics.reset()
            DiskQueue.removeAllPersisted()
        }
        LoopsAIAnalytics.configure(LoopsAIAnalyticsConfig(agentId: "shop", apiBaseURL: ingest, consentGiven: consentGiven))
        LoopsAIAnalytics.beginRemoteConfigDecision()
        let visitorId = LoopsAIAnalytics.core?.store.visitorId()
        DiskQueue(agentId: "shop", endpoint: ingest).enqueue(data("purchase_completed"), eventName: "purchase_completed")
        return visitorId
    }

    private var shopQueueCount: Int { DiskQueue(agentId: "shop", endpoint: ingest).count }

    func testUndecidedConsentKeepsQueueAndIdentityButCollectsNothing() {
        let visitorId = configureUndecided(consentGiven: false)

        LoopsAIAnalytics.applyRemoteConsent(nil)
        LoopsAIAnalytics.track("add_to_cart", properties: ["product_id": "42"])
        LoopsAIAnalytics.core?.emitter.flushSync()

        XCTAssertEqual(LoopsAIAnalytics.core?.isStarted, false)
        XCTAssertEqual(shopQueueCount, 1)
        XCTAssertEqual(LoopsAIAnalytics.core?.store.peekVisitorId(), visitorId)

        LoopsAIAnalytics.setConsent(true)
        XCTAssertEqual(LoopsAIAnalytics.core?.isStarted, true)
        XCTAssertGreaterThanOrEqual(shopQueueCount, 1)
    }

    func testDenialAfterUndecidedWipesQueueAndIdentity() {
        _ = configureUndecided(consentGiven: false)
        LoopsAIAnalytics.applyRemoteConsent(nil)

        LoopsAIAnalytics.setConsent(false)

        XCTAssertEqual(shopQueueCount, 0)
        XCTAssertNil(LoopsAIAnalytics.core?.store.peekVisitorId())
    }

    func testUndecidedConsentStopsRunningCollector() {
        _ = configureUndecided(consentGiven: true)

        LoopsAIAnalytics.applyRemoteConsent(nil)

        XCTAssertEqual(LoopsAIAnalytics.core?.isStarted, false)
        XCTAssertEqual(shopQueueCount, 0)
    }

    func testUndecidedConsentNeverOverridesHostGrant() {
        _ = configureUndecided(consentGiven: false)
        LoopsAIAnalytics.setConsent(true)

        LoopsAIAnalytics.applyRemoteConsent(nil)

        XCTAssertEqual(LoopsAIAnalytics.core?.isStarted, true)
    }

    func testQueueIsPartitionedByEndpoint() {
        addTeardownBlock { DiskQueue.removeAllPersisted() }
        DiskQueue(agentId: "shop", endpoint: ingest).enqueue(data("purchase_completed"), eventName: "purchase_completed")

        XCTAssertTrue(DiskQueue(agentId: "shop", endpoint: URL(string: "https://other.test")!).isEmpty)
        XCTAssertEqual(DiskQueue(agentId: "shop", endpoint: URL(string: "HTTPS://Ingest.test/")!).count, 1)

        DiskQueue(agentId: "shop", endpoint: URL(string: "https://ingest.test/Live")!)
            .enqueue(data("purchase_completed"), eventName: "purchase_completed")
        XCTAssertTrue(DiskQueue(agentId: "shop", endpoint: URL(string: "https://ingest.test/live")!).isEmpty)
    }

    func testRemoveDeletesOneEntryPerSentPayload() {
        let queue = DiskQueue(fileURL: fileURL)
        let line = data("screen_view")
        queue.enqueue(line, eventName: "screen_view")
        queue.enqueue(line, eventName: "screen_view")
        queue.remove([line])

        XCTAssertEqual(queue.count, 1)
    }

    // MARK: - Backoff

    func testPurchaseDuringBackoffWaitsForScheduledRetry() {
        StubServer.script([.status(429), .status(200)])
        let transport = makeTransport(retryDelays: [0.6])
        transport.post(event("begin_checkout", id: "checkout"))
        waitUntil { StubServer.bodies.count == 1 }
        RunLoop.current.run(until: Date().addingTimeInterval(0.1))

        transport.post(event("purchase_completed", id: "purchase"))
        settle()
        XCTAssertEqual(StubServer.bodies.count, 1)
        XCTAssertEqual(storedCount, 2)

        waitUntil { StubServer.bodies.count == 2 && self.storedCount == 0 }
        XCTAssertEqual(ids(in: StubServer.bodies[1]), ["checkout", "purchase"])
    }

    func testTimedFlushAfterExhaustionGetsFreshRetries() {
        StubServer.script([.status(503)])
        let transport = makeTransport(retryDelays: [0.01], flushInterval: 0.05)
        transport.post(event("purchase_completed"))
        waitUntil { StubServer.bodies.count == 2 }
        settle()
        XCTAssertEqual(StubServer.bodies.count, 2)

        StubServer.script([.status(503), .status(200)])
        transport.post(event("screen_view"))
        waitUntil { StubServer.bodies.count == 2 && self.storedCount == 0 }
    }

    // MARK: - Remote enablement

    func testPendingRemoteDecisionHoldsReplayUntilEnabled() {
        DiskQueue(fileURL: fileURL).enqueue(data("purchase_completed", id: "order"), eventName: "purchase_completed")
        let core = makeCore(makeTransport())
        core.emitter.beginRemoteDecision()
        core.start()
        core.transport.flush()
        settle()
        XCTAssertTrue(StubServer.bodies.isEmpty)

        core.emitter.resolveRemoteConfig(enabled: true)
        waitUntil { StubServer.bodies.flatMap { self.ids(in: $0) }.contains("order") }
        core.shutdown()
    }

    func testDisabledRemoteDecisionNeverSendsBacklog() {
        DiskQueue(fileURL: fileURL).enqueue(data("purchase_completed", id: "order"), eventName: "purchase_completed")
        let core = makeCore(makeTransport())
        core.emitter.beginRemoteDecision()
        core.start()
        core.emitter.resolveRemoteConfig(enabled: false)
        core.shutdown()
        settle()

        XCTAssertTrue(StubServer.bodies.isEmpty)
        XCTAssertEqual(storedCount, 1)
    }

    func testEnablementWithoutConsentDoesNotSendBacklog() {
        DiskQueue(fileURL: fileURL).enqueue(data("purchase_completed"), eventName: "purchase_completed")
        let core = makeCore(makeTransport())
        core.emitter.beginRemoteDecision()
        core.emitter.resolveRemoteConfig(enabled: true)
        settle()

        XCTAssertTrue(StubServer.bodies.isEmpty)
        core.shutdown()
    }

    func testDisablingRunningCollectorPersistsQueuedCheckoutWithoutSending() {
        let core = makeCore(makeTransport())
        core.start()
        settle()
        let gate = DispatchSemaphore(value: 0)
        core.emitter.performOrdered { _ = gate.wait(timeout: .now() + 3) }
        core.emitter.track("begin_checkout", path: "/", properties: [:])
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.1) { gate.signal() }
        core.shutdown()
        settle()

        XCTAssertTrue(StubServer.bodies.isEmpty)
        let stored = DiskQueue(fileURL: fileURL).peekBatch(maxCount: 200, maxBytes: .max)
        XCTAssertTrue(stored.contains { String(decoding: $0, as: UTF8.self).contains("begin_checkout") })
    }

    func testRevokeWaitsForRemoteDisableTeardown() {
        final class SlowTransport: Transporting, @unchecked Sendable {
            let entered = DispatchSemaphore(value: 0)
            let gate = DispatchSemaphore(value: 0)
            func post(_ event: [String: Any]) {}
            func cancelAll() {
                entered.signal()
                _ = gate.wait(timeout: .now() + 3)
            }
        }
        LoopsAIAnalytics.reset()
        let transport = SlowTransport()
        LoopsAIAnalytics.core = LoopsAIAnalytics.Core(
            config: LoopsAIAnalyticsConfig(agentId: "agent-queue", apiBaseURL: ingest, consentGiven: true),
            store: IdentityStore(defaults: freshDefaults()),
            transport: transport
        )
        DispatchQueue.global().async { LoopsAIAnalytics.resolveRemoteConfig(enabled: false) }
        XCTAssertEqual(transport.entered.wait(timeout: .now() + 3), .success)

        let revoked = expectation(description: "revoked")
        revoked.isInverted = true
        let done = expectation(description: "done")
        DispatchQueue.global().async {
            LoopsAIAnalytics.setConsent(false)
            revoked.fulfill()
            done.fulfill()
        }
        wait(for: [revoked], timeout: 0.2)
        transport.gate.signal()
        wait(for: [done], timeout: 3)
        LoopsAIAnalytics.reset()
    }

    func testShutdownPersistsEventsStillInEmitter() {
        StubServer.script([.offline])
        let core = makeCore(makeTransport())
        core.start()
        (0..<30).forEach { core.emitter.track("custom_\($0)", path: "/", properties: [:]) }
        core.shutdown()

        let stored = DiskQueue(fileURL: fileURL).peekBatch(maxCount: 200, maxBytes: .max)
        XCTAssertTrue(stored.contains { String(decoding: $0, as: UTF8.self).contains("custom_29") })
    }
}
