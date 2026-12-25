import XCTest
@testable import LoopsAIAnalytics
@testable import LoopsAIChatSDK

/// Coordinator-side defaults: opt-in toggles and fail-closed `enabled`.
final class LoopsAnalyticsCoordinatorTests: XCTestCase {

    override func tearDown() {
        DataLayerCollector.shared.autoHookFirebase = false
        AutoTracker.shared.autoTrackScreens = true
        AutoTracker.shared.autoTrackTouches = false
        LoopsAIAnalytics.resolveRemoteConfig(enabled: false)
        super.tearDown()
    }

    private func uniqueAgentId() -> String {
        "agent" + UUID().uuidString.replacingOccurrences(of: "-", with: "")
    }

    func testDefaultOptionsAreOptIn() {
        let options = LoopsAIAnalyticsOptions()
        XCTAssertTrue(options.autoTrackScreens)
        XCTAssertFalse(options.autoTrackTouches)
        XCTAssertFalse(options.autoHookFirebase)

        let config = LoopsAIAnalyticsConfig(
            agentId: "agt_1",
            apiBaseURL: URL(string: "https://ingest.loopsai.com")!,
            consentGiven: true
        )
        XCTAssertTrue(config.autoTrackScreens)
        XCTAssertFalse(config.autoTrackTouches)

        XCTAssertFalse(DataLayerCollector.shared.autoHookFirebase)
        XCTAssertTrue(AutoTracker.shared.autoTrackScreens)
        XCTAssertFalse(AutoTracker.shared.autoTrackTouches)
    }

    /// A missing/unreachable remote must not silently enable the collector.
    func testApplyRemoteNilFailsClosed() {
        let agentId = uniqueAgentId()
        LoopsAIAnalytics.configure(LoopsAIAnalyticsConfig(
            agentId: agentId,
            apiBaseURL: URL(string: "https://ingest.test.loopsai.com")!,
            consentGiven: true
        ))
        XCTAssertEqual(LoopsAIAnalytics._currentAgentId, agentId)

        LoopsAnalyticsCoordinator.shared.applyRemote(
            nil,
            agentId: agentId,
            environment: .production,
            analytics: LoopsAnalyticsConfig()
        )

        XCTAssertNil(LoopsAIAnalytics._currentAgentId)
    }

    /// An enabled remote config arms the pipeline for the agent.
    func testApplyRemoteEnabledConfiguresCore() {
        let agentId = uniqueAgentId()
        let remote = AnalyticsCollectorConfig.parse(["enabled": true])
        XCTAssertNotNil(remote)

        LoopsAnalyticsCoordinator.shared.applyRemote(
            remote,
            agentId: agentId,
            environment: .production,
            analytics: LoopsAnalyticsConfig()
        )

        XCTAssertEqual(LoopsAIAnalytics._currentAgentId, agentId)
    }

    private let ingest = URL(string: "https://ingest.loopsai.com")!

    private func storePurchase(agentId: String) {
        let event = #"{"name":"purchase_completed"}"#
        DiskQueue(agentId: agentId, endpoint: ingest).enqueue(Data(event.utf8), eventName: "purchase_completed")
    }

    private func applyRemote(_ node: [String: Any], agentId: String, options: LoopsAIAnalyticsOptions? = nil) {
        LoopsAnalyticsCoordinator.shared.applyRemote(
            AnalyticsCollectorConfig.parse(node),
            agentId: agentId,
            environment: .production,
            analytics: LoopsAnalyticsConfig(loopsAIAnalytics: options)
        )
    }

    /// Opt-in required and no host verdict yet: earlier consented events wait on disk.
    func testExplicitOptInWithoutVerdictKeepsQueue() {
        LoopsAIAnalytics.reset()
        let agentId = uniqueAgentId()
        addTeardownBlock { DiskQueue.removeAllPersisted() }
        storePurchase(agentId: agentId)

        applyRemote(["enabled": true, "consent_mode": "explicit_opt_in"], agentId: agentId)

        XCTAssertEqual(LoopsAIAnalytics.core?.isStarted, false)
        XCTAssertEqual(DiskQueue(agentId: agentId, endpoint: ingest).count, 1)
    }

    func testExplicitHostOptionDenialStillWipesQueue() {
        LoopsAIAnalytics.reset()
        let agentId = uniqueAgentId()
        storePurchase(agentId: agentId)

        applyRemote(
            ["enabled": true, "consent_mode": "explicit_opt_in"],
            agentId: agentId,
            options: LoopsAIAnalyticsOptions(consentGiven: false)
        )

        XCTAssertTrue(DiskQueue(agentId: agentId, endpoint: ingest).isEmpty)
    }

    /// The mode switch must stop the old collector even when the refresh also reconfigures it.
    func testSwitchToOptInWithReconfigureStopsAndWipes() {
        LoopsAIAnalytics.reset()
        let agentId = uniqueAgentId()
        applyRemote(["enabled": true, "consent_mode": "auto_grant"], agentId: agentId)
        XCTAssertEqual(LoopsAIAnalytics.core?.isStarted, true)
        storePurchase(agentId: agentId)

        applyRemote(
            ["enabled": true, "consent_mode": "explicit_opt_in", "idle_timeout_ms": 600_000],
            agentId: agentId
        )

        XCTAssertEqual(LoopsAIAnalytics.core?.isStarted, false)
        XCTAssertTrue(DiskQueue(agentId: agentId, endpoint: ingest).isEmpty)
    }

    /// The cached startup path must also notice that a running collector lost its grant.
    func testCachedRestartWithoutConsentOverrideStopsAndWipes() throws {
        LoopsAIAnalytics.reset()
        let agentId = uniqueAgentId()
        let unreachable = "http://127.0.0.1:1"
        let cacheKey = "com.loopsai.analytics.widgetconfig.127.0.0.1.\(agentId)"
        let cached: [String: Any] = ["enabled": true, "consent_mode": "explicit_opt_in", "endpoint": unreachable]
        UserDefaults.standard.set(try JSONSerialization.data(withJSONObject: cached), forKey: cacheKey)
        addTeardownBlock {
            UserDefaults.standard.removeObject(forKey: cacheKey)
            DiskQueue.removeAllPersisted()
        }
        let environment = LoopsEnvironment.custom(URL(string: unreachable)!)
        let coordinator = LoopsAnalyticsCoordinator.shared
        let queueURL = URL(string: unreachable)!

        coordinator.ensureStarted(
            agentId: agentId,
            environment: environment,
            analytics: LoopsAnalyticsConfig(loopsAIAnalytics: LoopsAIAnalyticsOptions(consentGiven: true))
        )
        _ = coordinator.pendingAgentId
        XCTAssertEqual(LoopsAIAnalytics.core?.isStarted, true)
        LoopsAIAnalytics.track("begin_checkout")
        LoopsAIAnalytics.core?.emitter.flushSync()
        LoopsAIAnalytics.core?.transport.flush()

        coordinator.ensureStarted(agentId: agentId, environment: environment, analytics: LoopsAnalyticsConfig())
        _ = coordinator.pendingAgentId

        XCTAssertEqual(LoopsAIAnalytics.core?.isStarted, false)
        XCTAssertTrue(DiskQueue(agentId: agentId, endpoint: queueURL).isEmpty)
    }

    /// No dashboard answer yet: the earlier consented queue must survive until it arrives.
    func testUncachedRestartKeepsQueueUntilAutoGrantArrives() {
        LoopsAIAnalytics.reset()
        addTeardownBlock { DiskQueue.removeAllPersisted() }
        let agentId = uniqueAgentId()
        let unreachable = URL(string: "http://127.0.0.1:1")!
        let environment = LoopsEnvironment.custom(unreachable)
        let coordinator = LoopsAnalyticsCoordinator.shared
        func options(consentGiven: Bool?) -> LoopsAnalyticsConfig {
            LoopsAnalyticsConfig(loopsAIAnalytics: LoopsAIAnalyticsOptions(
                enabled: true, endpoint: unreachable, consentGiven: consentGiven
            ))
        }
        var storedNames: [String] {
            DiskQueue(agentId: agentId, endpoint: unreachable).peekBatch(maxCount: 200, maxBytes: .max).compactMap {
                ((try? JSONSerialization.jsonObject(with: $0)) as? [String: Any])?["name"] as? String
            }
        }

        coordinator.ensureStarted(agentId: agentId, environment: environment, analytics: options(consentGiven: true))
        _ = coordinator.pendingAgentId
        LoopsAIAnalytics.track("begin_checkout")

        coordinator.ensureStarted(agentId: agentId, environment: environment, analytics: options(consentGiven: nil))
        _ = coordinator.pendingAgentId
        XCTAssertEqual(LoopsAIAnalytics.core?.isStarted, false)
        XCTAssertTrue(storedNames.contains("begin_checkout"))

        coordinator.applyRemote(
            AnalyticsCollectorConfig.parse(["enabled": true, "consent_mode": "auto_grant"]),
            agentId: agentId,
            environment: environment,
            analytics: options(consentGiven: nil)
        )
        XCTAssertEqual(LoopsAIAnalytics.core?.isStarted, true)
        XCTAssertTrue(storedNames.contains("begin_checkout"))
    }

    /// `auto_hook_firebase` arriving from the remote must flip the collector
    /// flag even though `start()` never installed the hook.
    func testRemoteAutoHookFirebaseEnablesCollectorFlag() {
        let remote = AnalyticsCollectorConfig.parse([
            "enabled": true,
            "auto_hook_firebase": true,
            "auto_track_screens": false,
        ])
        XCTAssertNotNil(remote)

        LoopsAnalyticsCoordinator.shared.applyAutoTrackToggles(
            options: nil, remote: remote)

        XCTAssertTrue(DataLayerCollector.shared.autoHookFirebase)
        XCTAssertFalse(AutoTracker.shared.autoTrackScreens)
        XCTAssertFalse(AutoTracker.shared.autoTrackTouches)
    }

    /// Remote can still switch touches on when no host option overrides it.
    func testRemoteAutoTrackTogglesApply() {
        let remote = AnalyticsCollectorConfig.parse([
            "enabled": true,
            "auto_track_touches": true,
            "auto_track_screens": false,
        ])
        XCTAssertNotNil(remote)

        LoopsAnalyticsCoordinator.shared.applyAutoTrackToggles(
            options: nil, remote: remote)

        XCTAssertTrue(AutoTracker.shared.autoTrackTouches)
        XCTAssertFalse(AutoTracker.shared.autoTrackScreens)
    }
}
