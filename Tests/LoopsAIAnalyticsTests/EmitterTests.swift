import XCTest
@testable import LoopsAIAnalytics

final class EmitterTests: XCTestCase {
    private var fx: EmitterFixture!

    override func setUp() {
        super.setUp()
        fx = EmitterFixture()
        Dedup.shared.reset()
        Dedup.shared.now = { [fx] in fx.clock.t * 1000 }
        SessionAttribution.shared.clear()
        ProductCatalog.shared.clear()
    }

    override func tearDown() {
        Dedup.shared.reset()
        Dedup.shared.now = { Date().timeIntervalSince1970 * 1000 }
        SessionAttribution.shared.clear()
        ProductCatalog.shared.clear()
        super.tearDown()
    }

    // MARK: - Consent gate

    func testGateClosedEmitsNothingAndPersistsNothing() {
        fx.gate.allowed = false
        fx.emitter.restoreSession()
        fx.emitter.screen("home", path: "/", context: nil)
        fx.emitter.track("add_to_cart", path: "/p/1", properties: ["product_id": "1"])
        fx.emitter.flushSync()
        XCTAssertTrue(fx.transport.events.isEmpty)
    }

    // MARK: - Screen lifecycle

    func testFirstScreenEmitsSessionStartThenScreenView() {
        fx.emitter.restoreSession()
        fx.emitter.flushSync()
        fx.emitter.screen("home", path: "/", context: nil)
        fx.emitter.flushSync()

        let names = fx.transport.events.compactMap { $0["name"] as? String }
        XCTAssertEqual(names, ["app_session_start", "screen_view"])

        let sv = fx.transport.events[1]
        XCTAssertEqual(props(of: sv)["screen"] as? String, "home")
        XCTAssertEqual(sv["path"] as? String, "/")
        XCTAssertEqual(sv["source"] as? String, "app_ios")
        XCTAssertEqual(sv["agent_id"] as? String, "agent-1")
        XCTAssertTrue(Sanitizer.isUuid(sv["site_visitor_id"] as? String))
        XCTAssertTrue(Sanitizer.isUuid(sv["site_session_id"] as? String))
        XCTAssertNotNil(sv["event_id"])
        XCTAssertNotNil(sv["occurred_at"])
    }

    func testScreenTransitionEmitsExitWithActiveMs() {
        fx.emitter.restoreSession()
        fx.emitter.screen("home", path: "/", context: nil)
        fx.emitter.flushSync()
        fx.clock.advance(2.5)
        fx.emitter.screen("detail", path: "/p/1", context: nil)
        fx.emitter.flushSync()

        let exit = fx.transport.last(named: "screen_exit")
        XCTAssertNotNil(exit)
        XCTAssertEqual(exit?["path"] as? String, "/")
        XCTAssertEqual(props(of: exit!)["active_ms"] as? Int, 2500)

        let names = fx.transport.events.compactMap { $0["name"] as? String }
        XCTAssertEqual(names, ["app_session_start", "screen_view", "screen_exit", "screen_view"])
    }

    func testScreenViewCarriesScreenContext() {
        fx.emitter.restoreSession()
        let ctx = AnalyticsScreenContext.detail(item: AnalyticsDetailItem(productId: "p1"))
        fx.emitter.screen("product", path: "/p/1", context: ctx)
        fx.emitter.flushSync()
        let sv = fx.transport.last(named: "screen_view")
        let sc = props(of: sv!)["screen_context"] as? [String: Any]
        XCTAssertEqual(sc?["kind"] as? String, "detail")
        XCTAssertEqual((sc?["item"] as? [String: Any])?["product_id"] as? String, "p1")
    }

    // MARK: - Track

    func testTrackUsesCurrentScreenPath() {
        fx.emitter.restoreSession()
        fx.emitter.screen("product", path: "/p/1", context: nil)
        fx.emitter.track("add_to_cart", path: "/p/1", properties: ["product_id": "1"])
        fx.emitter.flushSync()
        let ev = fx.transport.last(named: "add_to_cart")
        XCTAssertEqual(ev?["path"] as? String, "/p/1")
        XCTAssertEqual(props(of: ev!)["product_id"] as? String, "1")
    }

    func testTrackSanitizeDropsDenyKeys() {
        fx.emitter.restoreSession()
        fx.emitter.screen("home", path: "/", context: nil)
        fx.emitter.track("custom", path: "/", properties: ["email": "a@b.c", "product_id": "p1"])
        fx.emitter.flushSync()
        let ev = fx.transport.last(named: "custom")
        XCTAssertNil(props(of: ev!)["email"])
        XCTAssertEqual(props(of: ev!)["product_id"] as? String, "p1")
    }

    func testTrackNoSanitizeKeepsRawProps() {
        fx.emitter.restoreSession()
        fx.emitter.screen("home", path: "/", context: nil)
        fx.emitter.track("custom", path: "/", properties: ["email": "a@b.c"], sanitize: false)
        fx.emitter.flushSync()
        XCTAssertEqual(props(of: fx.transport.last(named: "custom")!)["email"] as? String, "a@b.c")
    }

    // MARK: - Session rotation

    func testIdleRotationEmitsSessionStartBeforeTrigger() {
        fx.emitter.restoreSession()
        fx.emitter.screen("home", path: "/", context: nil)
        fx.emitter.flushSync()
        fx.clock.advance(1801)
        fx.emitter.track("add_to_cart", path: "/", properties: ["product_id": "1"])
        fx.emitter.flushSync()

        let names = fx.transport.events.compactMap { $0["name"] as? String }
        XCTAssertEqual(names, [
            "app_session_start", "screen_view",
            "app_session_start", "screen_view", "add_to_cart",
        ])
        let sessions = fx.transport.events.compactMap { $0["site_session_id"] as? String }
        XCTAssertNotEqual(sessions[0], sessions[2])
    }

    // MARK: - Widget events

    func testWidgetEventSourceAndStreamFilter() {
        fx.emitter.restoreSession()
        fx.emitter.screen("home", path: "/", context: nil)
        fx.emitter.emitWidgetEvent(name: "add_to_cart", mappedName: nil, originStream: "widget",
                                   properties: ["product_id": "p1"])
        fx.emitter.emitWidgetEvent(name: "purchase_completed", mappedName: nil, originStream: "b2c_canonical",
                                   properties: ["transaction_id": "tx-9", "value": 1])
        fx.emitter.emitWidgetEvent(name: "purchase_completed", mappedName: nil, originStream: "b2c_customer",
                                   properties: ["transaction_id": "tx-8", "value": 1])
        fx.emitter.flushSync()

        let atc = fx.transport.last(named: "add_to_cart")
        XCTAssertEqual(atc?["source"] as? String, "widget")
        XCTAssertEqual(fx.transport.events(named: "purchase_completed").count, 0)
    }

    func testWidgetEventMappedName() {
        fx.emitter.restoreSession()
        fx.emitter.screen("home", path: "/", context: nil)
        fx.emitter.emitWidgetEvent(name: "product_card_click", mappedName: "listing_item_click",
                                   originStream: "widget", properties: ["product_id": "p1"])
        fx.emitter.flushSync()
        let ev = fx.transport.last(named: "product_card_click")
        XCTAssertEqual(props(of: ev!)["mapped_name"] as? String, "listing_item_click")
    }

    // MARK: - Purchase hygiene

    func testPurchaseNormalizesTransactionId() {
        fx.emitter.restoreSession()
        fx.emitter.screen("confirm", path: "/order-done", context: nil)
        fx.emitter.track("purchase_completed", path: "/order-done",
                         properties: ["transaction_id": " #1001 ", "value": 99.9, "currency": "TRY"])
        fx.emitter.flushSync()
        let ev = fx.transport.last(named: "purchase_completed")
        XCTAssertEqual(props(of: ev!)["transaction_id"] as? String, "1001")
        XCTAssertEqual(props(of: ev!)["value"] as? Double, 99.9)
    }

    func testPurchaseDedupByTransactionId() {
        fx.emitter.restoreSession()
        fx.emitter.screen("confirm", path: "/order-done", context: nil)
        fx.emitter.track("purchase_completed", path: "/order-done",
                         properties: ["transaction_id": "1001"])
        fx.emitter.track("purchase_completed", path: "/order-done",
                         properties: ["transaction_id": "#1001"])   // same order, DOM shape
        fx.emitter.flushSync()
        XCTAssertEqual(fx.transport.events(named: "purchase_completed").count, 1)
    }

    func testPurchaseEmailTxDropsEvent() {
        fx.emitter.restoreSession()
        fx.emitter.screen("confirm", path: "/order-done", context: nil)
        fx.emitter.track("purchase_completed", path: "/order-done",
                         properties: ["transaction_id": "user@example.com"])
        fx.emitter.flushSync()
        XCTAssertEqual(fx.transport.events(named: "purchase_completed").count, 0)
    }

    func testPurchaseClearsRememberedCart() {
        fx.store.rememberCartItem(["product_id": "p1"])
        fx.emitter.restoreSession()
        fx.emitter.screen("confirm", path: "/order-done", context: nil)
        fx.emitter.track("purchase_completed", path: "/order-done",
                         properties: ["transaction_id": "tx-1"])
        fx.emitter.flushSync()
        XCTAssertTrue(fx.store.rememberedCartItems().isEmpty)
    }

    // MARK: - Screen context enrichment

    func testPendingContextMergesIntoFirstScreenView() {
        fx.emitter.restoreSession()
        fx.emitter.updateScreenContext(.detail(item: AnalyticsDetailItem(productId: "p9")))
        fx.emitter.screen("product", path: "/p/9", context: nil)
        fx.emitter.flushSync()
        let sv = fx.transport.last(named: "screen_view")
        let sc = props(of: sv!)["screen_context"] as? [String: Any]
        XCTAssertEqual(sc?["kind"] as? String, "detail")
        XCTAssertEqual((sc?["item"] as? [String: Any])?["product_id"] as? String, "p9")
    }

    func testCommerceEventCarriesScreenContext() {
        fx.emitter.restoreSession()
        let ctx = AnalyticsScreenContext.detail(item: AnalyticsDetailItem(productId: "p1"))
        fx.emitter.screen("product", path: "/p/1", context: ctx)
        fx.emitter.track("add_to_cart", path: "/p/1", properties: ["product_id": "1"])
        fx.emitter.flushSync()
        let ev = fx.transport.last(named: "add_to_cart")
        let sc = props(of: ev!)["screen_context"] as? [String: Any]
        XCTAssertEqual(sc?["kind"] as? String, "detail")
        let pc = props(of: ev!)["page_context"] as? [String: Any]
        XCTAssertEqual(pc?["kind"] as? String, "detail")
    }

    func testUpdateScreenContextOnLiveScreen() {
        fx.emitter.restoreSession()
        fx.emitter.screen("product", path: "/p/1", context: nil)
        fx.emitter.updateScreenContext(.detail(item: AnalyticsDetailItem(productId: "p7")))
        fx.emitter.track("add_to_cart", path: "/p/1", properties: ["product_id": "7"])
        fx.emitter.flushSync()
        let sc = props(of: fx.transport.last(named: "add_to_cart")!)["screen_context"] as? [String: Any]
        XCTAssertEqual((sc?["item"] as? [String: Any])?["product_id"] as? String, "p7")
    }

    // MARK: - Widget identity on envelope

    func testWidgetIdentityJoinsEnvelope() {
        fx.bridge.setWidgetIdentity(anonUserId: "anon-1", conversationId: "conv-1")
        fx.emitter.restoreSession()
        fx.emitter.screen("home", path: "/", context: nil)
        fx.emitter.flushSync()
        let ev = fx.transport.last(named: "screen_view")
        XCTAssertEqual(ev?["anon_user_id"] as? String, "anon-1")
        XCTAssertEqual(ev?["conversation_id"] as? String, "conv-1")
    }

    func testNoWidgetIdentityNoKeys() {
        fx.emitter.restoreSession()
        fx.emitter.screen("home", path: "/", context: nil)
        fx.emitter.flushSync()
        let ev = fx.transport.last(named: "screen_view")
        XCTAssertNil(ev?["anon_user_id"])
        XCTAssertNil(ev?["conversation_id"])
    }

    // MARK: - Pre-config buffer

    func testPendingDecisionBuffersThenReplaysInOrder() {
        fx.emitter.restoreSession()
        fx.emitter.flushSync()
        fx.emitter.beginRemoteDecision()
        fx.emitter.screen("home", path: "/", context: nil)
        fx.emitter.track("add_to_cart", path: "/", properties: ["product_id": "1"])
        fx.emitter.flushSync()
        XCTAssertTrue(fx.transport.events.isEmpty)

        fx.emitter.resolveRemoteConfig(enabled: true)
        fx.emitter.flushSync()
        let names = fx.transport.events.compactMap { $0["name"] as? String }
        XCTAssertEqual(names, ["app_session_start", "screen_view", "add_to_cart"])
    }

    func testPendingDecisionDisabledDropsBuffer() {
        fx.emitter.restoreSession()
        fx.emitter.flushSync()
        fx.emitter.beginRemoteDecision()
        fx.emitter.screen("home", path: "/", context: nil)
        fx.emitter.flushSync()
        fx.emitter.resolveRemoteConfig(enabled: false)
        fx.emitter.flushSync()
        XCTAssertTrue(fx.transport.events.isEmpty)
    }

    func testReplayPreCoreEntries() {
        fx.emitter.restoreSession()
        fx.emitter.flushSync()
        fx.emitter.replay([
            .screen(name: "early", path: "/early", context: nil),
            .track(name: "add_to_cart", path: "/early", properties: ["product_id": "1"],
                   sanitize: true, sourceOverride: nil),
        ])
        fx.emitter.flushSync()
        let names = fx.transport.events.compactMap { $0["name"] as? String }
        XCTAssertEqual(names, ["app_session_start", "screen_view", "add_to_cart"])
        let sv = fx.transport.last(named: "screen_view")
        XCTAssertEqual(props(of: sv!)["screen"] as? String, "early")
    }

    // MARK: - Client context (Search API join)

    func testClientContextNilWhenNotAllowed() {
        fx.gate.allowed = false
        XCTAssertNil(fx.emitter.clientContext())
    }

    func testClientContextReturnsIds() {
        fx.bridge.setWidgetIdentity(anonUserId: "anon-1", conversationId: nil)
        fx.emitter.restoreSession()
        let ctx = fx.emitter.clientContext()
        XCTAssertNotNil(ctx)
        XCTAssertTrue(Sanitizer.isUuid(ctx?.id))
        XCTAssertTrue(Sanitizer.isUuid(ctx?.sessionId))
        XCTAssertEqual(ctx?.userId, "anon-1")
    }

    func testClientContextReturnsNilForStaleSessionWithoutEmitting() {
        fx.emitter.restoreSession()
        XCTAssertNotNil(fx.emitter.clientContext())
        fx.clock.advance(1801)
        XCTAssertNil(fx.emitter.clientContext())
        XCTAssertNil(fx.transport.last(named: "app_session_start"))
    }

    // MARK: - autoScreen

    func testAutoScreenEmitsScreenView() {
        fx.emitter.restoreSession()
        fx.emitter.autoScreen(name: "PLP", path: "/cat/1", pageType: "listing", context: nil)
        fx.emitter.flushSync()
        let sv = fx.transport.last(named: "screen_view")
        XCTAssertEqual(props(of: sv!)["screen"] as? String, "PLP")
        XCTAssertEqual(props(of: sv!)["page_type"] as? String, "listing")
    }

    // MARK: - Context object on envelope

    func testEnvelopeCarriesDeviceContext() {
        fx.emitter.restoreSession()
        fx.emitter.screen("home", path: "/", context: nil)
        fx.emitter.flushSync()
        let ctx = fx.transport.last(named: "screen_view")?["context"] as? [String: Any]
        XCTAssertEqual(ctx?["app_version"] as? String, "1.2.3")
        XCTAssertEqual(ctx?["device"] as? String, "iPhone17,2")
        XCTAssertEqual(ctx?["os_version"] as? String, "17.0")
        XCTAssertEqual(ctx?["locale"] as? String, "en-US")
    }
}
