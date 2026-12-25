import XCTest
@testable import LoopsAIAnalytics

final class DataLayerCollectorTests: XCTestCase {
    private var fx: EmitterFixture!
    private var core: LoopsAIAnalytics.Core!

    override func setUp() {
        super.setUp()
        fx = EmitterFixture()
        core = fx.makeCore()
        LoopsAIAnalytics.core = core
        Dedup.shared.reset()
        Dedup.shared.now = { [fx] in fx.clock.t * 1000 }
        SessionAttribution.shared.clear()
        ProductCatalog.shared.clear()
        core.start()
        core.emitter.flushSync()
    }

    override func tearDown() {
        LoopsAIAnalytics.core = nil
        Dedup.shared.reset()
        Dedup.shared.now = { Date().timeIntervalSince1970 * 1000 }
        SessionAttribution.shared.clear()
        ProductCatalog.shared.clear()
        super.tearDown()
    }

    private func ingest(_ name: String, _ payload: [String: Any] = [:]) {
        DataLayerCollector.shared.ingest(name: name, payload: payload)
        core.emitter.flushSync()
    }

    // MARK: - view_item

    func testViewItemEmitsScreenViewWithDetailContext() {
        core.emitter.screen("plp", path: "/cat", context: nil)
        core.emitter.flushSync()
        ingest("view_item", ["ecommerce": ["items": [["item_id": "p1", "item_name": "Shoe", "price": 99.9]]]])
        let sv = fx.transport.last(named: "screen_view")
        let sc = props(of: sv!)["screen_context"] as? [String: Any]
        XCTAssertEqual(sc?["kind"] as? String, "detail")
        XCTAssertEqual((sc?["item"] as? [String: Any])?["product_id"] as? String, "p1")
    }

    // MARK: - view_item_list

    func testViewItemListEmitsListingContext() {
        core.emitter.screen("plp", path: "/cat", context: nil)
        core.emitter.flushSync()
        ingest("view_item_list", [
            "ecommerce": ["items": [["item_id": "p1"], ["item_id": "p2"]]],
        ])
        let sv = fx.transport.last(named: "screen_view")
        let sc = props(of: sv!)["screen_context"] as? [String: Any]
        XCTAssertEqual(sc?["kind"] as? String, "listing")
        XCTAssertEqual((sc?["items"] as? [[String: Any]])?.count, 2)
    }

    func testWidgetListIdIsNotHostScreen() {
        core.emitter.screen("home", path: "/", context: nil)
        core.emitter.flushSync()
        let before = fx.transport.events.count
        ingest("view_item_list", [
            "item_list_id": "loopsai",
            "ecommerce": ["items": [["item_id": "p1"]]],
        ])
        XCTAssertEqual(fx.transport.events.count, before)
    }

    func testViewItemListSearchTermYieldsSearchContext() {
        core.emitter.screen("plp", path: "/search", context: nil)
        core.emitter.flushSync()
        ingest("view_item_list", [
            "search_term": "shoe",
            "ecommerce": ["items": [["item_id": "p1"]]],
        ])
        let sv = fx.transport.last(named: "screen_view")
        let sc = props(of: sv!)["screen_context"] as? [String: Any]
        XCTAssertEqual(sc?["kind"] as? String, "search")
        XCTAssertEqual(sc?["query_length"] as? Int, 4)
        XCTAssertEqual(sc?["result_count"] as? Int, 1)
    }

    // MARK: - add_to_cart

    func testAddToCartEmitsAndRemembersCartItem() {
        core.emitter.screen("product", path: "/p/1", context: nil)
        core.emitter.flushSync()
        ingest("add_to_cart", [
            "ecommerce": ["items": [["item_id": "p1", "price": 10.0, "quantity": 2]]],
        ])
        let ev = fx.transport.last(named: "add_to_cart")
        XCTAssertNotNil(ev)
        XCTAssertTrue(fx.store.rememberedCartItems().contains { ($0["product_id"] as? String) == "p1" })
    }

    func testAddToCartWidgetActionDedup() {
        Dedup.shared.markWidgetAction(name: "add_to_cart")
        core.emitter.screen("product", path: "/p/1", context: nil)
        core.emitter.flushSync()
        let before = fx.transport.events.count
        ingest("add_to_cart", ["ecommerce": ["items": [["item_id": "p1"]]]])
        XCTAssertEqual(fx.transport.events.count, before)
    }

    // MARK: - remove_from_cart

    func testRemoveFromCartForgetsItem() {
        fx.store.rememberCartItem(["product_id": "p1"])
        core.emitter.screen("cart", path: "/cart", context: nil)
        core.emitter.flushSync()
        ingest("remove_from_cart", ["ecommerce": ["items": [["item_id": "p1"]]]])
        XCTAssertTrue(fx.store.rememberedCartItems().isEmpty)
        XCTAssertNotNil(fx.transport.last(named: "remove_from_cart"))
    }

    // MARK: - begin_checkout

    func testCheckoutEmittedOncePerVisit() {
        core.emitter.screen("cart", path: "/cart", context: nil)
        core.emitter.flushSync()
        ingest("begin_checkout", ["value": 10])
        ingest("begin_checkout", ["value": 10])
        XCTAssertEqual(fx.transport.events(named: "begin_checkout").count, 1)
    }

    func testCheckoutAllowedAgainAfterScreenChange() {
        core.emitter.screen("cart", path: "/cart", context: nil)
        core.emitter.flushSync()
        ingest("begin_checkout")
        Dedup.shared.resetVisitScopedFlags()   // screen change resets visit flags
        ingest("begin_checkout")
        XCTAssertEqual(fx.transport.events(named: "begin_checkout").count, 2)
    }

    // MARK: - purchase_completed

    func testPurchaseEmittedOncePerVisit() {
        core.emitter.screen("confirm", path: "/done", context: nil)
        core.emitter.flushSync()
        ingest("purchase_completed", ["transaction_id": "tx-1", "value": 1])
        ingest("purchase_completed", ["transaction_id": "tx-2", "value": 1])
        XCTAssertEqual(fx.transport.events(named: "purchase_completed").count, 1)
        XCTAssertEqual(props(of: fx.transport.last(named: "purchase_completed")!)["client_observed"] as? Bool, true)
    }

    // MARK: - search_submit

    func testSearchSubmitDedupByLength() {
        core.emitter.screen("search", path: "/search", context: nil)
        core.emitter.flushSync()
        ingest("search_submit", ["search_term": "shoes", "result_count": 5])
        ingest("search_submit", ["search_term": "boots", "result_count": 5])   // same length
        ingest("search_submit", ["search_term": "sneakers!", "result_count": 1])
        XCTAssertEqual(fx.transport.events(named: "search_submit").count, 2)
    }

    func testSearchSubmitCarriesQueryOnlyWhenCaptureEnabled() {
        core.remoteCaptureQuery = true
        core.emitter.screen("search", path: "/search", context: nil)
        core.emitter.flushSync()
        ingest("search_submit", ["search_term": "shoes"])
        let ev = fx.transport.last(named: "search_submit")
        XCTAssertEqual(props(of: ev!)["query"] as? String, "shoes")

        core.remoteCaptureQuery = false
        Dedup.shared.reset()
        ingest("search_submit", ["search_term": "boots"])
        let ev2 = fx.transport.last(named: "search_submit")
        XCTAssertNil(props(of: ev2!)["query"])
        XCTAssertEqual(props(of: ev2!)["query_length"] as? Int, 5)
    }

    // MARK: - variant/filter/sort family

    func testVariantChangeRawKeyMerge() {
        core.emitter.screen("product", path: "/p/1", context: nil)
        core.emitter.flushSync()
        ingest("variant_change", ["item_variant": "42"])
        let ev = fx.transport.last(named: "variant_change")
        XCTAssertEqual(props(of: ev!)["item_variant"] as? String, "42")
    }

    // MARK: - rules-mapped custom events

    func testCustomEventMappedByRules() {
        core.remoteRules = AnalyticsCollectorRules(config: AnalyticsCollectorConfig(
            enabled: true, consentMode: nil, captureQuery: nil, idleTimeoutMs: nil,
            platformPreset: nil, pageRules: nil,
            eventTriggers: [AnalyticsEventTriggerRule(event: "add_to_cart", triggerType: "datalayer_event_name", attrName: nil, value: "custom_add")],
            fieldExtractors: nil, endpoint: nil,
            autoTrackScreens: nil, autoTrackTouches: nil, autoHookFirebase: nil
        ))
        core.emitter.screen("product", path: "/p/1", context: nil)
        core.emitter.flushSync()
        ingest("custom_add", ["product_id": "p1"])
        XCTAssertNotNil(fx.transport.last(named: "add_to_cart"))
    }

    func testUnmappedEventDropped() {
        core.emitter.screen("home", path: "/", context: nil)
        core.emitter.flushSync()
        let before = fx.transport.events.count
        ingest("some_random_event", ["x": 1])
        XCTAssertEqual(fx.transport.events.count, before)
    }

    // MARK: - core-less ingest is a no-op

    func testIngestWithoutCoreDrops() {
        LoopsAIAnalytics.core = nil
        let before = fx.transport.events.count
        DataLayerCollector.shared.ingest(name: "add_to_cart", payload: ["ecommerce": ["items": [["item_id": "p1"]]]])
        core.emitter.flushSync()
        XCTAssertEqual(fx.transport.events.count, before)
    }

    func testLinkClickClassifiesContactAndExternal() {
        core.emitter.screen("home", path: "/", context: nil)
        core.emitter.flushSync()
        ingest("link_click", ["href": "mailto:test@example.com"])
        let contact = fx.transport.last(named: "link_click")
        XCTAssertEqual(props(of: contact!)["link_type"] as? String, "contact")
        XCTAssertNil(props(of: contact!)["link_target"])

        ingest("link_click", ["url": "https://shop.example.com/item?secret=1"])
        let ext = fx.transport.last(named: "link_click")
        XCTAssertEqual(props(of: ext!)["link_type"] as? String, "external")
        XCTAssertEqual(props(of: ext!)["link_target"] as? String, "shop.example.com")
    }

    func testSearchResultsUpdateCarriesTimingAndZeroResults() {
        core.emitter.screen("search", path: "/search", context: nil)
        core.emitter.flushSync()
        ingest("search_results_update", [
            "search_id": "s-1",
            "trigger": "filter",
            "result_count": 0,
            "response_ms": 120,
            "api_ms": 80,
        ])
        let ev = fx.transport.last(named: "search_results_update")
        XCTAssertNotNil(ev)
        let p = props(of: ev!)
        XCTAssertEqual(p["search_id"] as? String, "s-1")
        XCTAssertEqual(p["trigger"] as? String, "filter")
        XCTAssertEqual(p["zero_results"] as? Bool, true)
        XCTAssertEqual(p["response_ms"] as? Int, 120)
        XCTAssertEqual(p["api_ms"] as? Int, 80)
    }

    func testScrollDepthIncludedOnScreenExit() {
        core.emitter.screen("home", path: "/home", context: nil)
        core.emitter.flushSync()
        AutoTracker.shared.recordScrollDepthPct(75)
        core.emitter.screen("next", path: "/next", context: nil)
        core.emitter.flushSync()
        let exit = fx.transport.last(named: "screen_exit")
        XCTAssertEqual(props(of: exit!)["scroll_depth_pct"] as? Int, 75)
    }
}
