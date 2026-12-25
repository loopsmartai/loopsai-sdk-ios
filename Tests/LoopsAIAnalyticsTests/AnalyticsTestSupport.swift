import Foundation
@testable import LoopsAIAnalytics

func freshDefaults(_ name: String = UUID().uuidString) -> UserDefaults {
    let suite = "com.loopsai.analytics.tests.\(name)"
    let d = UserDefaults(suiteName: suite)!
    d.removePersistentDomain(forName: suite)
    return d
}

final class FakeTransport: Transporting, @unchecked Sendable {
    private let lock = NSLock()
    private var _events: [[String: Any]] = []
    private var _cancelled = false

    var events: [[String: Any]] { lock.lock(); defer { lock.unlock() }; return _events }
    var cancelled: Bool { lock.lock(); defer { lock.unlock() }; return _cancelled }

    func post(_ event: [String: Any]) { lock.lock(); _events.append(event); lock.unlock() }
    func cancelAll() { lock.lock(); _cancelled = true; lock.unlock() }

    func events(named name: String) -> [[String: Any]] {
        events.filter { $0["name"] as? String == name }
    }

    func last(named name: String) -> [String: Any]? { events(named: name).last }
}

final class MutableClock: @unchecked Sendable {
    private let lock = NSLock()
    private var _t: TimeInterval

    init(_ t: TimeInterval) { _t = t }

    var t: TimeInterval {
        get { lock.lock(); defer { lock.unlock() }; return _t }
        set { lock.lock(); _t = newValue; lock.unlock() }
    }

    func advance(_ d: TimeInterval) { lock.lock(); _t += d; lock.unlock() }
}

final class Gate: @unchecked Sendable {
    var allowed = true
}

func props(of event: [String: Any]) -> [String: Any] {
    event["properties"] as? [String: Any] ?? [:]
}

/// Wires a real Emitter against a spy transport + injectable clock —
/// mirrors the Android EmitterFixture.
final class EmitterFixture {
    let defaults: UserDefaults
    let store: IdentityStore
    let sessionManager: SessionManager
    let bridge: IdentityBridge
    let transport = FakeTransport()
    let consent = Consent()
    let clock = MutableClock(1_700_000_000)
    let gate = Gate()
    let config: LoopsAIAnalyticsConfig
    let emitter: Emitter

    static let testContext = AnalyticsContext(
        appVersion: "1.2.3", device: "iPhone17,2", osVersion: "17.0", locale: "en-US"
    )

    init(
        agentId: String = "agent-1",
        captureQuery: Bool = false,
        idleTimeout: TimeInterval = 1800
    ) {
        defaults = freshDefaults()
        store = IdentityStore(defaults: defaults)
        sessionManager = SessionManager(store: store, idleTimeout: idleTimeout)
        bridge = IdentityBridge(defaults: defaults)
        config = LoopsAIAnalyticsConfig(
            agentId: agentId,
            apiBaseURL: URL(string: "https://ingest.test")!,
            consentGiven: true,
            idleTimeout: idleTimeout,
            captureQuery: captureQuery
        )
        emitter = Emitter(
            config: config,
            store: store,
            sessionManager: sessionManager,
            identityBridge: bridge,
            transport: transport,
            consent: consent,
            context: Self.testContext
        )
        sessionManager.now = { [clock] in clock.t }
        emitter.now = { [clock] in clock.t }
        emitter.isEmittingAllowed = { [gate] in gate.allowed }
    }

    /// A Core bound to the same store/bridge/transport — for collectors that
    /// reach the pipeline through `LoopsAIAnalytics.core`.
    func makeCore() -> LoopsAIAnalytics.Core {
        LoopsAIAnalytics.Core(
            config: config, store: store, identityBridge: bridge, transport: transport
        )
    }
}
