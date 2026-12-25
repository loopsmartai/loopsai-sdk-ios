import XCTest
import WebKit
@testable import LoopsAIChatSDK

/// Bridge-contract tests (native channel typed envelope).
final class LoopsAIBridgeTests: XCTestCase {

    // MARK: - Inbound envelope parsing

    func testParsesValidNativeActionEnvelope() {
        let body: [String: Any] = [
            "protocolVersion": 1,
            "type": "nativeAction",
            "name": "productQuoteChanged",
            "requestId": "req_123",
            "payload": ["product": ["code": "SKU1"]]
        ]
        let msg = LoopsAIInboundMessage(body: body)
        XCTAssertNotNil(msg)
        XCTAssertEqual(msg?.name, "productQuoteChanged")
        XCTAssertEqual(msg?.requestId, "req_123")
        XCTAssertEqual(msg?.protocolVersion, 1)
        XCTAssertNotNil(msg?.payload["product"])
    }

    func testRejectsNonNativeActionType() {
        let body: [String: Any] = ["type": "somethingElse", "name": "closeChat"]
        XCTAssertNil(LoopsAIInboundMessage(body: body))
    }

    func testRejectsMissingName() {
        let body: [String: Any] = ["type": "nativeAction", "payload": [:]]
        XCTAssertNil(LoopsAIInboundMessage(body: body))
    }

    func testRejectsLegacyFlatShape() {
        // The native channel ignores the iframe/embed flat `{action}` shape.
        let body: [String: Any] = ["action": "closeChat", "url": "https://x.com"]
        XCTAssertNil(LoopsAIInboundMessage(body: body))
    }

    func testDefaultsProtocolVersionWhenOmitted() {
        let body: [String: Any] = ["type": "nativeAction", "name": "ready"]
        let msg = LoopsAIInboundMessage(body: body)
        XCTAssertEqual(msg?.protocolVersion, LoopsAIBridgeProtocol.version)
        XCTAssertEqual(msg?.payload.isEmpty, true)
    }

    // MARK: - Allowlists (frozen for v1)

    func testWebActionAllowlistMatchesContract() {
        let expected: Set<String> = [
            "ready", "closeChat", "openProduct", "openModule", "openExternalUrl",
            "requestTokenRefresh", "trackEvent", "zestEvent", "respondingStateChange",
            "productQuoteChanged", "conversationActive", "newChatStarted",
            "persistSession", "overlayOpen", "overlayClosed", "cartRequest",
            "productQuestionStatus"
        ]
        let actual = Set(LoopsAIBridgeProtocol.WebAction.allCases.map(\.rawValue))
        XCTAssertEqual(actual, expected)
    }

    func testUnknownWebActionIsNotConstructible() {
        XCTAssertNil(LoopsAIBridgeProtocol.WebAction(rawValue: "deleteEverything"))
    }

    func testNativeActionRawValuesMatchContract() {
        XCTAssertEqual(LoopsAIBridgeProtocol.NativeAction.initConfig.rawValue, "initConfig")
        XCTAssertEqual(LoopsAIBridgeProtocol.NativeAction.sendUserMessage.rawValue, "sendUserMessage")
        XCTAssertEqual(LoopsAIBridgeProtocol.NativeAction.searchEscalation.rawValue, "searchEscalation")
        XCTAssertEqual(LoopsAIBridgeProtocol.NativeAction.startTryOnFromQuote.rawValue, "startTryOnFromQuote")
        XCTAssertEqual(LoopsAIBridgeProtocol.NativeAction.quoteProduct.rawValue, "quoteProduct")
        XCTAssertEqual(LoopsAIBridgeProtocol.NativeAction.startVoiceMode.rawValue, "startVoiceMode")
        XCTAssertEqual(LoopsAIBridgeProtocol.NativeAction.syncCustomerDetails.rawValue, "syncCustomerDetails")
        XCTAssertEqual(LoopsAIBridgeProtocol.NativeAction.setWebsiteFont.rawValue, "setWebsiteFont")
        XCTAssertEqual(LoopsAIBridgeProtocol.NativeAction.setAnalyticsConsent.rawValue, "setAnalyticsConsent")
        XCTAssertEqual(LoopsAIBridgeProtocol.NativeAction.clearProductQuote.rawValue, "clearProductQuote")
        XCTAssertEqual(LoopsAIBridgeProtocol.NativeAction.closeOverlays.rawValue, "closeOverlays")
        XCTAssertEqual(LoopsAIBridgeProtocol.NativeAction.mobileStateChange.rawValue, "mobileStateChange")
        XCTAssertEqual(LoopsAIBridgeProtocol.NativeAction.widgetVisibility.rawValue, "widgetVisibility")
        XCTAssertEqual(LoopsAIBridgeProtocol.NativeAction.cartResult.rawValue, "cartResult")
        XCTAssertEqual(LoopsAIBridgeProtocol.NativeAction.cartUpdated.rawValue, "cartUpdated")
    }

    // MARK: - Feature flags

    func testFeatureFlagsDefaultEmptyPayload() {
        XCTAssertTrue(LoopsFeatureFlags.default.payload().isEmpty)
    }

    func testFeatureFlagsPayloadOnlyIncludesSetFlags() {
        let flags = LoopsFeatureFlags(virtualTryOnEnabled: false, searchEscalationEnabled: true)
        let payload = flags.payload()
        XCTAssertEqual(payload["searchEscalationEnabled"] as? Bool, true)
        XCTAssertEqual(payload["virtualTryOnEnabled"] as? Bool, false)
        XCTAssertNil(payload["productSuggestionEnabled"])
        XCTAssertNil(payload["outfitSuggestionEnabled"])
        XCTAssertEqual(payload.count, 2)
    }

    func testProtocolVersionIsOne() {
        XCTAssertEqual(LoopsAIBridgeProtocol.version, 1)
        XCTAssertEqual(LoopsAIBridgeProtocol.messageType, "nativeAction")
    }

    @MainActor
    func testWarmPreloadDoesNotReportVisibilityUntilPresented() {
        let fixture = makeWarmFixture(entryPoint: "story_banner")
        defer { fixture.cleanup() }
        let vc = fixture.controller

        XCTAssertEqual(fixture.webView.names, [])

        vc.openWithSearch("prepared search")
        XCTAssertEqual(fixture.webView.names, ["searchEscalation"])

        vc.viewDidAppear(false)
        XCTAssertEqual(fixture.webView.names, ["searchEscalation", "widgetVisibility"])
        XCTAssertEqual(fixture.webView.envelopes.last?["payload"] as? [String: Bool], ["visible": true])

        vc.engineDidBecomeReady()
        XCTAssertEqual(fixture.webView.names, ["searchEscalation", "widgetVisibility"])

        vc.willMove(toParent: nil)
        XCTAssertEqual(fixture.webView.names, ["searchEscalation", "widgetVisibility", "widgetVisibility"])
        XCTAssertEqual(fixture.webView.envelopes.last?["payload"] as? [String: Bool], ["visible": false])

        vc.willMove(toParent: nil)
        XCTAssertEqual(fixture.webView.names, ["searchEscalation", "widgetVisibility", "widgetVisibility"])
    }

    @MainActor
    func testReadyAfterAppearanceDeliversPendingThenVisibility() {
        let fixture = makeWarmFixture(entryPoint: "story_banner")
        defer { fixture.cleanup() }
        let engine = fixture.engine
        let vc = fixture.controller

        engine.isWebReady = false
        vc.viewDidAppear(false)
        vc.openWithSearch("first")
        vc.openWithSearch("last")
        XCTAssertEqual(fixture.webView.names, [])

        engine.isWebReady = true
        vc.engineDidBecomeReady()
        XCTAssertEqual(fixture.webView.names, ["searchEscalation", "widgetVisibility"])
        XCTAssertEqual(
            (fixture.webView.envelopes[0]["payload"] as? [String: Any])?["query"] as? String,
            "last"
        )
        XCTAssertEqual(fixture.webView.envelopes[1]["payload"] as? [String: Bool], ["visible": true])
    }

    @MainActor
    func testColdLoadSendsEntryPointOnlyInFirstURL() {
        let fixture = makeWarmFixture(entryPoint: " Story_Banner ")
        defer { fixture.cleanup() }
        let vc = fixture.controller

        vc.startNewConversation()
        let firstURL = fixture.webView.loadedRequests.last?.url
        let firstQuery = firstURL.flatMap {
            URLComponents(url: $0, resolvingAgainstBaseURL: false)?.queryItems
        }
        XCTAssertEqual(firstQuery?.first { $0.name == "openIntent" }?.value, "story_banner")

        vc.viewDidAppear(false)
        XCTAssertTrue(fixture.webView.envelopes.isEmpty)
        fixture.engine.markReady()
        XCTAssertEqual(fixture.webView.names, ["initConfig", "initContext", "widgetVisibility"])
        XCTAssertEqual(fixture.webView.envelopes.last?["payload"] as? [String: Bool], ["visible": true])

        vc.startNewConversation()
        XCTAssertEqual(fixture.webView.loadedRequests.count, 2)
        let secondURL = fixture.webView.loadedRequests.last?.url
        let secondQuery = secondURL.flatMap {
            URLComponents(url: $0, resolvingAgainstBaseURL: false)?.queryItems
        }
        XCTAssertFalse(secondQuery?.contains { $0.name == "openIntent" } ?? true)
    }

    @MainActor
    func testWarmEntryPointIsSentOnlyOnFirstVisibleTransition() {
        let fixture = makeWarmFixture(entryPoint: " Story_Banner ")
        defer { fixture.cleanup() }
        let vc = fixture.controller

        XCTAssertTrue(vc.webView === fixture.webView)
        XCTAssertTrue(fixture.webView.envelopes.isEmpty)

        vc.viewDidAppear(false)
        let first = fixture.webView.envelopes.last?["payload"] as? [String: Any]
        XCTAssertEqual(first?["visible"] as? Bool, true)
        XCTAssertEqual(first?["openSource"] as? String, "story_banner")

        vc.viewDidDisappear(false)
        XCTAssertEqual(fixture.webView.envelopes.last?["payload"] as? [String: Bool], ["visible": false])

        vc.viewDidAppear(false)
        XCTAssertEqual(fixture.webView.names, ["widgetVisibility", "widgetVisibility", "widgetVisibility"])
        XCTAssertEqual(fixture.webView.envelopes.last?["payload"] as? [String: Bool], ["visible": true])
    }

    @MainActor
    func testPreloadedControllerRemovedBeforeAppearanceSendsNoVisibility() {
        let fixture = makeWarmFixture()
        fixture.controller.willMove(toParent: nil)
        XCTAssertEqual(fixture.webView.names, [])
        fixture.cleanup()
    }

    @MainActor
    func testDismissingAncestorSuppressesReadyVisibility() {
        let fixture = makeWarmFixture()
        defer { fixture.cleanup() }
        let parent = DismissingParentController()
        parent.addChild(fixture.controller)
        fixture.controller.didMove(toParent: parent)
        fixture.controller.viewDidAppear(false)
        fixture.controller.engineDidBecomeReady()
        XCTAssertEqual(fixture.webView.names, [])
    }

    @MainActor
    func testCoveredControllerReportsHiddenAndReopenedWithoutTeardown() {
        let fixture = makeWarmFixture()
        defer { fixture.cleanup() }
        let vc = fixture.controller
        vc.viewDidAppear(false)
        vc.viewDidDisappear(false)
        XCTAssertEqual(fixture.webView.names, ["widgetVisibility", "widgetVisibility"])
        XCTAssertEqual(fixture.webView.envelopes.last?["payload"] as? [String: Bool], ["visible": false])
        XCTAssertTrue(fixture.engine.presenter === vc)
        XCTAssertTrue(vc.webView === fixture.webView)
        vc.viewDidAppear(false)
        XCTAssertEqual(fixture.webView.names, ["widgetVisibility", "widgetVisibility", "widgetVisibility"])
        XCTAssertEqual(fixture.webView.envelopes.last?["payload"] as? [String: Bool], ["visible": true])
        vc.viewDidAppear(false)
        XCTAssertEqual(fixture.webView.names.count, 3)
    }

    @MainActor
    func testPresentationInsideReadyCallbackKeepsSearchBeforeVisibility() {
        let fixture = makeWarmFixture()
        defer { fixture.cleanup() }
        let delegate = PresentingReadyDelegate()
        fixture.controller.delegate = delegate
        fixture.controller.engineDidBecomeReady()
        XCTAssertEqual(fixture.webView.names, ["searchEscalation", "widgetVisibility"])
        XCTAssertEqual((fixture.webView.envelopes.first?["payload"] as? [String: Any])?["query"] as? String, "ready search")
        XCTAssertEqual(fixture.webView.envelopes.last?["payload"] as? [String: Bool], ["visible": true])
    }

    @MainActor
    func testReloadAfterVisibleReportsVisibilityToReplacementDocument() {
        let fixture = makeWarmFixture()
        defer { fixture.cleanup() }
        let vc = fixture.controller
        let engine = fixture.engine

        vc.viewDidAppear(false)
        XCTAssertEqual(fixture.webView.names, ["widgetVisibility"])
        XCTAssertEqual(fixture.webView.envelopes.last?["payload"] as? [String: Bool], ["visible": true])

        engine.isWebReady = false
        fixture.webView.envelopes.removeAll()

        engine.markReady()
        XCTAssertEqual(fixture.webView.names, ["initConfig", "initContext", "widgetVisibility"])
        XCTAssertEqual(fixture.webView.envelopes.last?["payload"] as? [String: Bool], ["visible": true])

        engine.markReady()
        XCTAssertEqual(fixture.webView.names, ["initConfig", "initContext", "widgetVisibility"])
    }

    @MainActor
    func testProductQuestionOnWarmReuseLoadsFreshWithOpenIntent() {
        let fixture = makeWarmFixture()
        defer { fixture.cleanup() }
        let vc = fixture.controller

        vc.askProductQuestion("Beden önerir misin?", product: ["code": "SKU-1"])

        XCTAssertFalse(fixture.engine.isWebReady)
        let url = fixture.webView.loadedRequests.last?.url?.absoluteString ?? ""
        XCTAssertTrue(url.contains("fresh=true"))
        XCTAssertTrue(url.contains("openIntent=product_question"))
    }

    @MainActor
    func testProductQuestionRepostsSameIntentOnRepeatedReadiness() {
        let fixture = makeWarmFixture()
        defer { fixture.cleanup() }
        let vc = fixture.controller

        vc.askProductQuestion("Kumaşı nedir?", product: ["code": "SKU-1"])
        vc.webView(fixture.webView, didCommit: nil)
        fixture.engine.markReady()
        fixture.engine.markReady()

        let sent = fixture.webView.envelopes.filter { $0["name"] as? String == "sendProductQuestion" }
        XCTAssertEqual(sent.count, 2)
        XCTAssertEqual(
            (sent[0]["payload"] as? [String: Any])?["intentId"] as? String,
            (sent[1]["payload"] as? [String: Any])?["intentId"] as? String
        )
    }

    @MainActor
    func testProductQuestionNotDeliveredToPreviousDocument() {
        let fixture = makeWarmFixture()
        defer { fixture.cleanup() }
        let vc = fixture.controller

        vc.askProductQuestion("Kumaşı nedir?", product: ["code": "SKU-1"])
        fixture.engine.markReady()
        XCTAssertEqual(
            fixture.webView.envelopes.filter { $0["name"] as? String == "sendProductQuestion" }.count,
            0
        )
        vc.didReceiveProductQuestionStatus(["intentId": "any", "status": "accepted"])

        vc.webView(fixture.webView, didCommit: nil)
        fixture.engine.markReady()
        XCTAssertEqual(
            fixture.webView.envelopes.filter { $0["name"] as? String == "sendProductQuestion" }.count,
            1
        )
    }

    @MainActor
    func testProductQuestionIgnoresMismatchedAck() {
        let fixture = makeWarmFixture()
        defer { fixture.cleanup() }
        let vc = fixture.controller

        vc.askProductQuestion("Kumaşı nedir?", product: ["code": "SKU-1"])
        vc.webView(fixture.webView, didCommit: nil)
        fixture.engine.markReady()
        vc.didReceiveProductQuestionStatus(["intentId": "not-the-intent", "status": "accepted"])
        fixture.engine.markReady()

        let sent = fixture.webView.envelopes.filter { $0["name"] as? String == "sendProductQuestion" }
        XCTAssertEqual(sent.count, 2)
    }

    @MainActor
    func testProductQuestionStopsDeliveryAfterMatchingAck() {
        let fixture = makeWarmFixture()
        defer { fixture.cleanup() }
        let vc = fixture.controller

        vc.askProductQuestion("Kumaşı nedir?", product: ["code": "SKU-1"])
        vc.webView(fixture.webView, didCommit: nil)
        fixture.engine.markReady()

        let sent = fixture.webView.envelopes.filter { $0["name"] as? String == "sendProductQuestion" }
        let intentId = (sent.first?["payload"] as? [String: Any])?["intentId"] as? String
        XCTAssertNotNil(intentId)
        vc.didReceiveProductQuestionStatus(["intentId": intentId ?? "", "status": "accepted"])
        fixture.engine.markReady()

        XCTAssertEqual(
            fixture.webView.envelopes.filter { $0["name"] as? String == "sendProductQuestion" }.count,
            1
        )
    }

    @MainActor
    func testProductQuestionOnWarmReuseUsesPresenterLaunchConfigAndContext() {
        let agentId = UUID().uuidString
        let firstConfig = LoopsAIChatConfig(
            agentId: agentId,
            initialContext: LoopsAIChatContext(productContext: ["code": "COAT-A"]),
            features: LoopsFeatureFlags(virtualTryOnEnabled: false),
            showCloseButton: false
        )
        let webView = CapturingWebView(
            frame: .zero,
            configuration: LoopsChatWebViewPool.shared.makeConfiguration()
        )
        let bridge = LoopsAIChatBridge()
        let engine = LoopsChatEngine(
            webView: webView,
            bridge: bridge,
            config: firstConfig,
            sessionStore: LoopsSessionStore(),
            analyticsDispatcher: firstConfig.analytics.makeDispatcher()
        )
        bridge.engine = engine
        engine.isWebReady = true
        engine.loadedURL = firstConfig.chatURL(anonUserId: nil, conversationId: nil)
        LoopsChatWebViewPool.shared.store(engine, forKey: firstConfig.webCacheKey)
        defer { LoopsChatWebViewPool.shared.purge(key: firstConfig.webCacheKey) }

        let secondConfig = LoopsAIChatConfig(
            agentId: agentId,
            initialContext: LoopsAIChatContext(productContext: ["code": "SHOE-B"]),
            features: LoopsFeatureFlags(virtualTryOnEnabled: true),
            showCloseButton: false,
            productQuestion: LoopsProductQuestion(question: "Su geçirmez mi?", product: ["code": "SHOE-B"])
        )
        XCTAssertEqual(firstConfig.webCacheKey, secondConfig.webCacheKey)

        let vc = LoopsAIChatViewController(config: secondConfig)
        vc.loadViewIfNeeded()
        vc.webView(webView, didCommit: nil)
        engine.markReady()

        let initConfigIndex = webView.envelopes.firstIndex { $0["name"] as? String == "initConfig" }
        let initContextIndex = webView.envelopes.firstIndex { $0["name"] as? String == "initContext" }
        let questionIndex = webView.envelopes.firstIndex { $0["name"] as? String == "sendProductQuestion" }

        XCTAssertNotNil(initConfigIndex)
        XCTAssertNotNil(initContextIndex)
        XCTAssertNotNil(questionIndex)
        if let initContextIndex, let questionIndex {
            XCTAssertLessThan(initContextIndex, questionIndex)
        }

        let initConfigPayload = (webView.envelopes[initConfigIndex!]["payload"] as? [String: Any])?["config"] as? [String: Any]
        XCTAssertEqual(initConfigPayload?["virtualTryOnEnabled"] as? Bool, true)

        let initContextPayload = webView.envelopes[initContextIndex!]["payload"] as? [String: Any]
        let productContext = initContextPayload?["productContext"] as? [String: Any]
        XCTAssertEqual(productContext?["code"] as? String, "SHOE-B")

        vc.willMove(toParent: nil)
    }

    @MainActor
    func testColdLaunchSearchOmittedAfterStartNewConversation() {
        let fixture = makeColdFixture(initialSearchQuery: "linen shirt", initialSearchProductsOnly: false)
        defer { fixture.cleanup() }
        let vc = fixture.controller

        XCTAssertEqual(fixture.webView.loadedRequests.count, 1)
        let firstQuery = queryMap(fixture.webView.loadedRequests.first?.url)
        XCTAssertEqual(firstQuery["initialSearch"], "linen shirt")
        XCTAssertEqual(firstQuery["searchProductsOnly"], "false")
        XCTAssertEqual(firstQuery["suppressWelcome"], "true")

        vc.webView(fixture.webView, didFinish: nil)
        vc.engineDidBecomeReady()

        vc.startNewConversation()
        XCTAssertEqual(fixture.webView.loadedRequests.count, 2)
        let secondQuery = queryMap(fixture.webView.loadedRequests.last?.url)
        XCTAssertEqual(secondQuery["fresh"], "true")
        XCTAssertNil(secondQuery["initialSearch"])
        XCTAssertNil(secondQuery["searchProductsOnly"])
        XCTAssertNil(secondQuery["suppressWelcome"])
    }

    @MainActor
    func testWarmLaunchSearchOmittedAfterStartNewConversation() {
        let agentId = UUID().uuidString
        let baseConfig = LoopsAIChatConfig(agentId: agentId, showCloseButton: false)
        let webView = CapturingWebView(
            frame: .zero,
            configuration: LoopsChatWebViewPool.shared.makeConfiguration()
        )
        let bridge = LoopsAIChatBridge()
        let engine = LoopsChatEngine(
            webView: webView,
            bridge: bridge,
            config: baseConfig,
            sessionStore: LoopsSessionStore(),
            analyticsDispatcher: baseConfig.analytics.makeDispatcher()
        )
        bridge.engine = engine
        engine.isWebReady = true
        engine.loadedURL = baseConfig.chatURL(anonUserId: nil, conversationId: nil)
        LoopsChatWebViewPool.shared.store(engine, forKey: baseConfig.webCacheKey)
        defer { LoopsChatWebViewPool.shared.purge(key: baseConfig.webCacheKey) }

        let vc = LoopsAIChatViewController(config: LoopsAIChatConfig(
            agentId: agentId,
            showCloseButton: false,
            initialSearchQuery: "linen shirt",
            initialSearchProductsOnly: false
        ))
        vc.loadViewIfNeeded()
        defer { vc.willMove(toParent: nil) }

        let escalations = webView.envelopes.filter { $0["name"] as? String == "searchEscalation" }
        XCTAssertEqual(escalations.count, 1)
        let payload = escalations.first?["payload"] as? [String: Any]
        XCTAssertEqual(payload?["query"] as? String, "linen shirt")
        XCTAssertEqual(payload?["isOnlySearchProducts"] as? Bool, false)

        vc.startNewConversation()
        XCTAssertEqual(webView.loadedRequests.count, 1)
        let newConversationQuery = queryMap(webView.loadedRequests.last?.url)
        XCTAssertEqual(newConversationQuery["fresh"], "true")
        XCTAssertNil(newConversationQuery["initialSearch"])
        XCTAssertNil(newConversationQuery["searchProductsOnly"])
        XCTAssertNil(newConversationQuery["suppressWelcome"])
    }

    @MainActor
    func testFailedFirstColdLoadPreservesPendingLaunchSearchForRetry() {
        let fixture = makeColdFixture(initialSearchQuery: "linen shirt", initialSearchProductsOnly: false)
        defer { fixture.cleanup() }
        let vc = fixture.controller
        let error = NSError(domain: NSURLErrorDomain, code: NSURLErrorNotConnectedToInternet)

        XCTAssertEqual(fixture.webView.loadedRequests.count, 1)
        XCTAssertEqual(queryMap(fixture.webView.loadedRequests[0].url)["initialSearch"], "linen shirt")

        vc.webView(fixture.webView, didFailProvisionalNavigation: nil, withError: error)
        vc.retryTapped()

        XCTAssertEqual(fixture.webView.loadedRequests.count, 2)
        let retryQuery = queryMap(fixture.webView.loadedRequests[1].url)
        XCTAssertEqual(retryQuery["initialSearch"], "linen shirt")
        XCTAssertEqual(retryQuery["searchProductsOnly"], "false")
        XCTAssertEqual(retryQuery["suppressWelcome"], "true")

        vc.webView(fixture.webView, didFail: nil, withError: error)
        vc.retryTapped()

        XCTAssertEqual(fixture.webView.loadedRequests.count, 3)
        let secondRetryQuery = queryMap(fixture.webView.loadedRequests[2].url)
        XCTAssertEqual(secondRetryQuery["initialSearch"], "linen shirt")
        XCTAssertEqual(secondRetryQuery["searchProductsOnly"], "false")
        XCTAssertEqual(secondRetryQuery["suppressWelcome"], "true")

        vc.webView(fixture.webView, didFinish: nil)
        vc.startNewConversation()

        XCTAssertEqual(fixture.webView.loadedRequests.count, 4)
        let newConversationQuery = queryMap(fixture.webView.loadedRequests[3].url)
        XCTAssertEqual(newConversationQuery["fresh"], "true")
        XCTAssertNil(newConversationQuery["initialSearch"])
        XCTAssertNil(newConversationQuery["searchProductsOnly"])
        XCTAssertNil(newConversationQuery["suppressWelcome"])
    }

    @MainActor
    func testColdLaunchSearchClearedWhenStartNewConversationCalledBeforeLoadFinishes() {
        let fixture = makeColdFixture(initialSearchQuery: "linen shirt")
        defer { fixture.cleanup() }
        let vc = fixture.controller

        XCTAssertEqual(fixture.webView.loadedRequests.count, 1)
        XCTAssertEqual(queryMap(fixture.webView.loadedRequests[0].url)["initialSearch"], "linen shirt")

        vc.startNewConversation()

        XCTAssertEqual(fixture.webView.loadedRequests.count, 2)
        let secondQuery = queryMap(fixture.webView.loadedRequests[1].url)
        XCTAssertEqual(secondQuery["fresh"], "true")
        XCTAssertNil(secondQuery["initialSearch"])
        XCTAssertNil(secondQuery["searchProductsOnly"])
        XCTAssertNil(secondQuery["suppressWelcome"])
    }
}

@MainActor
private final class DismissingParentController: UIViewController {
    override var isBeingDismissed: Bool { true }
}

@MainActor
private final class PresentingReadyDelegate: LoopsAIChatDelegate {
    func loopsAIChatDidBecomeReady(_ viewController: LoopsAIChatViewController) {
        viewController.viewDidAppear(false)
        viewController.openWithSearch("ready search")
    }
}

@MainActor
private final class CapturingWebView: WKWebView {
    var envelopes: [[String: Any]] = []
    var loadedRequests: [URLRequest] = []

    var names: [String] { envelopes.compactMap { $0["name"] as? String } }

    override func load(_ request: URLRequest) -> WKNavigation? {
        loadedRequests.append(request)
        return nil
    }

    override func evaluateJavaScript(
        _ javaScriptString: String,
        completionHandler: (@MainActor (Any?, (any Error)?) -> Void)? = nil
    ) {
        if let start = javaScriptString.range(of: "window.postMessage("),
           let end = javaScriptString.range(of: ", '*');", options: .backwards),
           start.upperBound < end.lowerBound,
           let data = String(javaScriptString[start.upperBound..<end.lowerBound]).data(using: .utf8),
           let envelope = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            envelopes.append(envelope)
        }
        completionHandler?(nil, nil)
    }
}

@MainActor
private struct WarmFixture {
    let config: LoopsAIChatConfig
    let engine: LoopsChatEngine
    let controller: LoopsAIChatViewController
    let webView: CapturingWebView

    func cleanup() {
        controller.willMove(toParent: nil)
        LoopsChatWebViewPool.shared.purge(key: config.webCacheKey)
    }
}

@MainActor
private func makeWarmFixture(entryPoint: String? = nil) -> WarmFixture {
    let config = LoopsAIChatConfig(agentId: UUID().uuidString, showCloseButton: false)
    let webView = CapturingWebView(
        frame: .zero,
        configuration: LoopsChatWebViewPool.shared.makeConfiguration()
    )
    let bridge = LoopsAIChatBridge()
    let engine = LoopsChatEngine(
        webView: webView,
        bridge: bridge,
        config: config,
        sessionStore: LoopsSessionStore(),
        analyticsDispatcher: config.analytics.makeDispatcher()
    )
    bridge.engine = engine
    engine.isWebReady = true
    engine.loadedURL = config.chatURL(anonUserId: nil, conversationId: nil)
    LoopsChatWebViewPool.shared.store(engine, forKey: config.webCacheKey)
    let controller = LoopsAIChatViewController(config: LoopsAIChatConfig(
        agentId: config.agentId,
        showCloseButton: config.showCloseButton,
        entryPoint: entryPoint
    ))
    controller.loadViewIfNeeded()
    webView.envelopes.removeAll()
    return WarmFixture(config: config, engine: engine, controller: controller, webView: webView)
}

@MainActor
private struct ColdFixture {
    let controller: LoopsAIChatViewController
    let webView: CapturingWebView

    func cleanup() {
        controller.willMove(toParent: nil)
    }
}

@MainActor
private func makeColdFixture(
    initialSearchQuery: String? = nil,
    initialSearchProductsOnly: Bool = true
) -> ColdFixture {
    let config = LoopsAIChatConfig(
        agentId: UUID().uuidString,
        showCloseButton: false,
        keepAliveEnabled: false,
        initialSearchQuery: initialSearchQuery,
        initialSearchProductsOnly: initialSearchProductsOnly
    )
    var capturedWebView: CapturingWebView?
    let controller = LoopsAIChatViewController(config: config)
    controller.webViewFactory = { configuration in
        let wv = CapturingWebView(frame: .zero, configuration: configuration)
        capturedWebView = wv
        return wv
    }
    controller.sessionBootstrap = { complete in
        complete()
    }
    controller.loadViewIfNeeded()
    return ColdFixture(controller: controller, webView: capturedWebView!)
}

private func queryMap(_ url: URL?) -> [String: String] {
    guard let url,
          let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems else {
        return [:]
    }
    return Dictionary(uniqueKeysWithValues: items.map { ($0.name, $0.value ?? "") })
}
