import XCTest
@testable import LoopsAIAnalytics

final class DedupTests: XCTestCase {
    private var clock: MutableClock!
    private var dedup: Dedup { Dedup.shared }

    override func setUp() {
        super.setUp()
        clock = MutableClock(1_700_000_000_000)   // Dedup.now is milliseconds
        dedup.now = { [clock] in clock.t }
        dedup.reset()
    }

    override func tearDown() {
        dedup.reset()
        dedup.now = { Date().timeIntervalSince1970 * 1000 }
        super.tearDown()
    }

    // MARK: - DOM fire window

    func testDomFireWithinWindow() {
        dedup.markDomFire(name: "add_to_cart", productId: "p1")
        clock.advance(Dedup.domWindowMs - 1)
        XCTAssertTrue(dedup.wasRecentlyFiredViaDom(name: "add_to_cart", productId: "p1"))
        dedup.markDomFire(name: "add_to_cart", productId: "p1")
        clock.advance(Dedup.domWindowMs)
        XCTAssertFalse(dedup.wasRecentlyFiredViaDom(name: "add_to_cart", productId: "p1"))
    }

    func testDomFireConsumesOneMarkPerMatch() {
        dedup.markDomFire(name: "add_to_cart", productId: "p1")
        XCTAssertTrue(dedup.wasRecentlyFiredViaDom(name: "add_to_cart", productId: "p1"))
        XCTAssertFalse(dedup.wasRecentlyFiredViaDom(name: "add_to_cart", productId: "p1"))
    }

    func testDomFireScopedPerEventAndProduct() {
        dedup.markDomFire(name: "add_to_cart", productId: "p1")
        XCTAssertFalse(dedup.wasRecentlyFiredViaDom(name: "add_to_cart", productId: "p2"))
        XCTAssertFalse(dedup.wasRecentlyFiredViaDom(name: "view_item", productId: "p1"))
    }

    // MARK: - Widget actions

    func testWidgetActionConsumedOnce() {
        dedup.markWidgetAction(name: "add_to_cart")
        XCTAssertTrue(dedup.consumeWidgetAction(name: "add_to_cart"))
        XCTAssertFalse(dedup.consumeWidgetAction(name: "add_to_cart"))
    }

    func testWidgetActionExpiresAfterWindow() {
        dedup.markWidgetAction(name: "add_to_cart")
        clock.advance(Dedup.widgetActionWindowMs + 1)
        XCTAssertFalse(dedup.consumeWidgetAction(name: "add_to_cart"))
    }

    func testWidgetCartMutationWildcardCoversCartActions() {
        dedup.markWidgetCartMutation()
        XCTAssertTrue(dedup.consumeWidgetAction(name: "add_to_cart"))
        dedup.markWidgetCartMutation()
        XCTAssertTrue(dedup.consumeWidgetAction(name: "remove_from_cart"))
    }

    func testWidgetItemsFiredStampsProductsAndAction() {
        dedup.markWidgetItemsFired(name: "add_to_cart", properties: [
            "items": [["item_id": "i1"], ["sku": "s1"]],
            "product_id": "p9",
        ])
        XCTAssertTrue(dedup.consumeWidgetAction(name: "add_to_cart"))
        XCTAssertTrue(dedup.wasRecentlyFiredViaDom(name: "add_to_cart", productId: "i1"))
        XCTAssertTrue(dedup.wasRecentlyFiredViaDom(name: "add_to_cart", productId: "s1"))
        XCTAssertTrue(dedup.wasRecentlyFiredViaDom(name: "add_to_cart", productId: "p9"))
    }

    func testProductIdsExtractsAllKeys() {
        let ids = Dedup.productIds(in: [
            "items": [["item_id": "i1", "product_main_id": "m1"]],
            "product_id": "p1",
            "sku": "s1",
        ])
        XCTAssertTrue(ids.contains("i1"))
        XCTAssertTrue(ids.contains("m1"))
        XCTAssertTrue(ids.contains("p1"))
        XCTAssertTrue(ids.contains("s1"))
    }

    // MARK: - Search submit

    func testSearchSubmitLengthScoped() {
        dedup.markSearchSubmit(queryLength: 5)
        XCTAssertTrue(dedup.wasRecentSearchSubmit(queryLength: 5))
        XCTAssertFalse(dedup.wasRecentSearchSubmit(queryLength: 6))
        XCTAssertFalse(dedup.wasRecentSearchSubmit(queryLength: nil))
    }

    func testSearchSubmitExpiresAfterWindow() {
        dedup.markSearchSubmit(queryLength: 5)
        clock.advance(Dedup.searchWindowMs + 1)
        XCTAssertFalse(dedup.wasRecentSearchSubmit(queryLength: 5))
    }

    // MARK: - Checkout

    func testCheckoutVisitFlagAndSafetyWindow() {
        dedup.markCheckoutEmitted()
        XCTAssertTrue(dedup.wasCheckoutEmittedThisVisit())
        clock.advance(Dedup.checkoutWindowMs + 60_000)
        XCTAssertTrue(dedup.wasCheckoutEmittedThisVisit())   // visit flag survives the window
        dedup.clearCheckoutDedup()
        XCTAssertFalse(dedup.wasCheckoutEmittedThisVisit())
    }

    // MARK: - Purchase flags

    func testPurchaseVisitFlags() {
        XCTAssertFalse(dedup.wasPurchaseEmittedThisVisit())
        dedup.markPurchaseEmitted()
        XCTAssertTrue(dedup.wasPurchaseEmittedThisVisit())
        XCTAssertFalse(dedup.wasDomPurchaseEmittedThisVisit())
        dedup.markDomPurchaseEmitted()
        XCTAssertTrue(dedup.wasDomPurchaseEmittedThisVisit())
    }

    func testResetVisitScopedFlags() {
        dedup.markPurchaseEmitted()
        dedup.markDomPurchaseEmitted()
        dedup.markCheckoutEmitted()
        dedup.resetVisitScopedFlags()
        XCTAssertFalse(dedup.wasPurchaseEmittedThisVisit())
        XCTAssertFalse(dedup.wasDomPurchaseEmittedThisVisit())
        XCTAssertFalse(dedup.wasCheckoutEmittedThisVisit())
    }

    func testResetClearsEverything() {
        dedup.markDomFire(name: "add_to_cart", productId: "p1")
        dedup.markWidgetAction(name: "add_to_cart")
        dedup.markSearchSubmit(queryLength: 5)
        dedup.markCheckoutEmitted()
        dedup.reset()
        XCTAssertFalse(dedup.wasRecentlyFiredViaDom(name: "add_to_cart", productId: "p1"))
        XCTAssertFalse(dedup.consumeWidgetAction(name: "add_to_cart"))
        XCTAssertFalse(dedup.wasRecentSearchSubmit(queryLength: 5))
        XCTAssertFalse(dedup.wasCheckoutEmittedThisVisit())
    }
}
