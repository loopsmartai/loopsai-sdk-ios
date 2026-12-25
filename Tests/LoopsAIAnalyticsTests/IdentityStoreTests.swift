import XCTest
@testable import LoopsAIAnalytics

final class IdentityStoreTests: XCTestCase {
    private var defaults: UserDefaults!
    private var store: IdentityStore!

    override func setUp() {
        super.setUp()
        defaults = freshDefaults()
        store = IdentityStore(defaults: defaults)
    }

    func testVisitorIdPersists() {
        let a = store.visitorId()
        XCTAssertTrue(Sanitizer.isUuid(a))
        XCTAssertEqual(store.visitorId(), a)
    }

    func testVisitorIdSelfHealFromLiveSession() {
        let vid = UUID().uuidString.lowercased()
        store.writeSession(.init(id: UUID().uuidString.lowercased(), lastActivityAt: Date().timeIntervalSince1970, visitorId: vid))
        XCTAssertEqual(store.visitorId(), vid)
        XCTAssertEqual(defaults.string(forKey: "com.loopsai.analytics.visitorId"), vid)
    }

    func testVisitorIdSelfHealSkipsStaleSession() {
        let stale = Date().timeIntervalSince1970 - 7200
        store.writeSession(.init(id: UUID().uuidString.lowercased(), lastActivityAt: stale, visitorId: "00000000-0000-0000-0000-0000000000aa"))
        let vid = store.visitorId(now: Date().timeIntervalSince1970, idleTimeout: 1800)
        XCTAssertNotEqual(vid, "00000000-0000-0000-0000-0000000000aa")
    }

    func testSessionRoundTrip() {
        let s = IdentityStore.StoredSession(id: UUID().uuidString.lowercased(), lastActivityAt: 1234, visitorId: "v")
        store.writeSession(s)
        XCTAssertEqual(store.session(), s)
    }

    func testCartMemory() {
        store.rememberCartItem(["product_id": "p1", "name": "Shoe"])
        store.rememberCartItem(["product_id": "p2"])
        var cart = store.rememberedCartItems()
        XCTAssertEqual(cart.count, 2)
        store.rememberCartItem(["product_id": "p1", "name": "Updated"])
        cart = store.rememberedCartItems()
        XCTAssertEqual(cart.count, 2)
        store.forgetCartItem("p1")
        cart = store.rememberedCartItems()
        XCTAssertEqual(cart.count, 1)
        XCTAssertEqual(cart.first?["product_id"] as? String, "p2")
        store.clearRememberedCartItems()
        XCTAssertTrue(store.rememberedCartItems().isEmpty)
    }

    func testCartItemWithoutProductIdIgnored() {
        store.rememberCartItem(["name": "no-id"])
        XCTAssertTrue(store.rememberedCartItems().isEmpty)
    }

    func testDomPurchaseTTL() {
        store.markDomPurchase(path: "/order-done", orderNo: nil, now: 1000)
        XCTAssertTrue(store.wasRecentDomPurchase(path: "/order-done", orderNo: nil, now: 1000 + 1799))
        XCTAssertFalse(store.wasRecentDomPurchase(path: "/order-done", orderNo: nil, now: 1000 + 1801))
        XCTAssertFalse(store.wasRecentDomPurchase(path: "/other", orderNo: nil, now: 1000))
    }

    func testTransactionDedup() {
        XCTAssertFalse(store.markTransactionSeen("tx-1", now: 1000))
        XCTAssertTrue(store.markTransactionSeen("tx-1", now: 1001))
        XCTAssertFalse(store.markTransactionSeen("tx-2", now: 1001))
    }

    func testTransactionDedupExpires() {
        XCTAssertFalse(store.markTransactionSeen("tx-1", now: 1000))
        let later: TimeInterval = 1000 + 31 * 24 * 3600
        XCTAssertFalse(store.markTransactionSeen("tx-1", now: later))
    }

    func testClearAll() {
        _ = store.visitorId()
        store.writeSession(.init(id: UUID().uuidString.lowercased(), lastActivityAt: 1, visitorId: nil))
        store.rememberCartItem(["product_id": "p1"])
        store.markDomPurchase(path: "/x", orderNo: nil, now: 1)
        _ = store.markTransactionSeen("tx", now: 1)
        store.clearAll()
        XCTAssertNil(store.session())
        XCTAssertTrue(store.rememberedCartItems().isEmpty)
        XCTAssertFalse(store.wasRecentDomPurchase(path: "/x", orderNo: nil, now: 2))
        XCTAssertFalse(store.markTransactionSeen("tx", now: 2))
    }
}
