import XCTest
import WebKit
@testable import LoopsAIChatSDK

final class LoopsCartBridgeTests: XCTestCase {

    func testParsesCartRequestEnvelope() {
        let body: [String: Any] = [
            "protocolVersion": 1,
            "type": "nativeAction",
            "name": "cartRequest",
            "requestId": "req_cart_1",
            "payload": ["operation": "addToCart", "productCode": "SKU-1", "quantity": 2]
        ]
        let msg = LoopsAIInboundMessage(body: body)
        XCTAssertNotNil(msg)
        XCTAssertEqual(msg?.name, "cartRequest")
        XCTAssertEqual(msg?.requestId, "req_cart_1")
        XCTAssertEqual(msg?.payload["operation"] as? String, "addToCart")
        XCTAssertEqual((msg?.payload["quantity"] as? NSNumber)?.intValue, 2)
        XCTAssertEqual(LoopsAIBridgeProtocol.WebAction(rawValue: "cartRequest"), .cartRequest)
    }

    func testCartOperationRawValuesMatchContract() {
        XCTAssertEqual(LoopsCartOperation.addToCart.rawValue, "addToCart")
        XCTAssertEqual(LoopsCartOperation.removeFromCart.rawValue, "removeFromCart")
        XCTAssertEqual(LoopsCartOperation.updateQuantity.rawValue, "updateQuantity")
        XCTAssertEqual(LoopsCartOperation.getCart.rawValue, "getCart")
    }

    func testCartReasonRawValuesMatchContract() {
        XCTAssertEqual(LoopsCartReason.outOfStock.rawValue, "OUT_OF_STOCK")
        XCTAssertEqual(LoopsCartReason.invalidVariant.rawValue, "INVALID_VARIANT")
        XCTAssertEqual(LoopsCartReason.invalidQuantity.rawValue, "INVALID_QUANTITY")
        XCTAssertEqual(LoopsCartReason.maxQuantity.rawValue, "MAX_QUANTITY")
        XCTAssertEqual(LoopsCartReason.productNotAvailable.rawValue, "PRODUCT_NOT_AVAILABLE")
        XCTAssertEqual(LoopsCartReason.unknownError.rawValue, "UNKNOWN_ERROR")
    }

    func testCartItemPayloadOmitsNilFields() {
        var item = LoopsCartItem(productCode: "SKU-1", quantity: 2)
        let minimal = item.toPayload()
        XCTAssertEqual(minimal.count, 2)
        XCTAssertEqual(minimal["productCode"] as? String, "SKU-1")
        XCTAssertEqual(minimal["quantity"] as? Int, 2)

        item.name = "Suit"
        item.unitPrice = 99.5
        item.category3 = "Jackets"
        item.discount = 10
        let full = item.toPayload()
        XCTAssertEqual(full["name"] as? String, "Suit")
        XCTAssertEqual(full["unitPrice"] as? Double, 99.5)
        XCTAssertEqual(full["category3"] as? String, "Jackets")
        XCTAssertEqual(full["discount"] as? Double, 10)
        XCTAssertNil(full["imageUrl"])
        XCTAssertNil(full["coupon"])
    }

    func testCartSnapshotPayload() {
        var snapshot = LoopsCartSnapshot(items: [LoopsCartItem(productCode: "SKU-1", quantity: 1)])
        let minimal = snapshot.toPayload()
        XCTAssertEqual((minimal["items"] as? [[String: Any]])?.count, 1)
        XCTAssertNil(minimal["total"])
        XCTAssertNil(minimal["checkoutUrl"])

        snapshot.itemCount = 1
        snapshot.total = 49.9
        snapshot.currency = "TRY"
        snapshot.checkoutUrl = "https://shop.example/checkout"
        let full = snapshot.toPayload()
        XCTAssertEqual(full["itemCount"] as? Int, 1)
        XCTAssertEqual(full["total"] as? Double, 49.9)
        XCTAssertEqual(full["currency"] as? String, "TRY")
        XCTAssertEqual(full["checkoutUrl"] as? String, "https://shop.example/checkout")
    }

    func testCartResultFactories() {
        let success = LoopsCartResult.success(requestId: "r1")
        XCTAssertTrue(success.success)
        XCTAssertNil(success.reason)
        XCTAssertNil(success.cart)

        let failure = LoopsCartResult.failure(requestId: "r2", reason: .maxQuantity)
        XCTAssertFalse(failure.success)
        XCTAssertEqual(failure.reason, .maxQuantity)
    }

    @MainActor
    func testInitConfigIncludesHostCapabilitiesWithAndWithoutCartHandler() {
        let fixture = CartFixture()
        defer { fixture.cleanup() }

        fixture.bridge.sendInitConfig(to: fixture.webView, config: fixture.config, hasCartHandler: true)
        var payload = fixture.webView.envelopes.last?["payload"] as? [String: Any]
        XCTAssertEqual(payload?["hostCapabilities"] as? [String], ["cart"])
        XCTAssertNotNil(payload?["config"])

        fixture.bridge.sendInitConfig(to: fixture.webView, config: fixture.config)
        payload = fixture.webView.envelopes.last?["payload"] as? [String: Any]
        XCTAssertEqual(payload?["hostCapabilities"] as? [String], [])
        XCTAssertNotNil(payload?["config"])
    }

    @MainActor
    func testControllerRetainsInlineCartHandler() {
        let controller = LoopsAIChatViewController(
            config: LoopsAIChatConfig(agentId: UUID().uuidString),
            cartHandler: MockCartHandler()
        )

        XCTAssertNotNil(controller.cartHandler)
    }

    @MainActor
    func testChangingCartHandlerAvailabilitySendsInitConfigWhenReady() {
        let fixture = CartFixture()
        defer { fixture.cleanup() }
        fixture.webView.envelopes.removeAll()

        fixture.controller.cartHandler = MockCartHandler()
        fixture.controller.cartHandler = MockCartHandler()
        fixture.controller.cartHandler = nil

        let initConfigs = fixture.webView.envelopes.filter { $0["name"] as? String == "initConfig" }
        XCTAssertEqual(initConfigs.count, 2)
        XCTAssertEqual(initConfigs.compactMap { envelope in
            let payload = envelope["payload"] as? [String: Any]
            return payload?["hostCapabilities"] as? [String]
        }, [["cart"], []])
    }

    @MainActor
    func testSendCartResultEnvelopeShape() {
        let fixture = CartFixture()
        defer { fixture.cleanup() }
        var snapshot = LoopsCartSnapshot(items: [LoopsCartItem(productCode: "SKU-1", quantity: 2)])
        snapshot.itemCount = 2

        fixture.bridge.sendCartResult(
            .success(requestId: "req_9", cart: snapshot),
            operation: .addToCart,
            to: fixture.webView
        )

        let envelope = fixture.webView.envelopes.last
        XCTAssertEqual(envelope?["name"] as? String, "cartResult")
        XCTAssertEqual(envelope?["requestId"] as? String, "req_9")
        XCTAssertEqual(envelope?["type"] as? String, "nativeAction")
        XCTAssertEqual(envelope?["protocolVersion"] as? Int, 1)
        let payload = envelope?["payload"] as? [String: Any]
        XCTAssertEqual(payload?["requestId"] as? String, "req_9")
        XCTAssertEqual(payload?["operation"] as? String, "addToCart")
        XCTAssertEqual(payload?["success"] as? Bool, true)
        XCTAssertNotNil(payload?["cart"])
    }

    @MainActor
    func testSendCartUpdatedEnvelopeShape() {
        let fixture = CartFixture()
        defer { fixture.cleanup() }

        fixture.bridge.sendCartUpdated(
            LoopsCartSnapshot(items: [LoopsCartItem(productCode: "SKU-1", quantity: 1)]),
            to: fixture.webView
        )

        let envelope = fixture.webView.envelopes.last
        XCTAssertEqual(envelope?["name"] as? String, "cartUpdated")
        let payload = envelope?["payload"] as? [String: Any]
        let cart = payload?["cart"] as? [String: Any]
        XCTAssertEqual((cart?["items"] as? [[String: Any]])?.count, 1)
    }

    @MainActor
    func testCartRequestWithoutHandlerRepliesNotSupported() {
        let fixture = CartFixture()
        defer { fixture.cleanup() }

        fixture.controller.handleCartRequest(
            LoopsCartRequest(requestId: "req_ns", operation: .addToCart, productCode: "SKU-1", quantity: 1)
        )

        let envelope = fixture.webView.envelopes.last
        XCTAssertEqual(envelope?["name"] as? String, "cartResult")
        XCTAssertEqual(envelope?["requestId"] as? String, "req_ns")
        let payload = envelope?["payload"] as? [String: Any]
        XCTAssertEqual(payload?["success"] as? Bool, false)
        XCTAssertEqual(payload?["reason"] as? String, "NOT_SUPPORTED")
        XCTAssertEqual(payload?["operation"] as? String, "addToCart")
    }

    @MainActor
    func testCartRequestCompletionRepliesOnlyOnce() {
        let fixture = CartFixture()
        defer { fixture.cleanup() }
        let handler = MockCartHandler()
        fixture.controller.cartHandler = handler

        fixture.controller.handleCartRequest(
            LoopsCartRequest(requestId: "req_once", operation: .addToCart, productCode: "SKU-1", quantity: 1)
        )
        XCTAssertEqual(handler.requests.count, 1)

        let completion = handler.completions[0]
        completion(.success(requestId: "req_once"))
        completion(.success(requestId: "req_once"))

        let drained = expectation(description: "main queue drained")
        DispatchQueue.main.async { drained.fulfill() }
        waitForExpectations(timeout: 2)

        let replies = fixture.webView.envelopes.filter { $0["name"] as? String == "cartResult" }
        XCTAssertEqual(replies.count, 1)
        XCTAssertEqual(replies.first?["requestId"] as? String, "req_once")
    }

    @MainActor
    func testCartRequestCompletionFromBackgroundThreadIsDelivered() {
        let fixture = CartFixture()
        defer { fixture.cleanup() }
        let handler = MockCartHandler()
        fixture.controller.cartHandler = handler

        fixture.controller.handleCartRequest(
            LoopsCartRequest(requestId: "req_bg", operation: .getCart)
        )

        handler.completions[0](.success(requestId: "req_bg"))

        let drained = expectation(description: "main queue drained")
        DispatchQueue.main.async { drained.fulfill() }
        waitForExpectations(timeout: 2)

        let replies = fixture.webView.envelopes.filter { $0["name"] as? String == "cartResult" }
        XCTAssertEqual(replies.count, 1)
    }

    @MainActor
    func testNotifyCartUpdatedSendsWhenReady() {
        let fixture = CartFixture()
        defer { fixture.cleanup() }
        fixture.controller.notifyCartUpdated(LoopsCartSnapshot(items: []))
        XCTAssertTrue(fixture.webView.envelopes.contains { $0["name"] as? String == "cartUpdated" })
    }
}

private final class MockCartHandler: LoopsAICartHandler {
    var requests: [LoopsCartRequest] = []
    var completions: [@Sendable (LoopsCartResult) -> Void] = []

    func loopsAIChat(
        _ request: LoopsCartRequest,
        completion: @escaping @Sendable (LoopsCartResult) -> Void
    ) {
        requests.append(request)
        completions.append(completion)
    }
}

@MainActor
private final class CartCapturingWebView: WKWebView {
    var envelopes: [[String: Any]] = []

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
private final class CartFixture {
    let config: LoopsAIChatConfig
    let engine: LoopsChatEngine
    let bridge: LoopsAIChatBridge
    let controller: LoopsAIChatViewController
    let webView: CartCapturingWebView

    init() {
        let config = LoopsAIChatConfig(agentId: UUID().uuidString, showCloseButton: false)
        let webView = CartCapturingWebView(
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
        self.config = config
        self.engine = engine
        self.bridge = bridge
        self.webView = webView
        self.controller = LoopsAIChatViewController(config: config)
        LoopsChatWebViewPool.shared.store(engine, forKey: config.webCacheKey)
        controller.loadViewIfNeeded()
    }

    func cleanup() {
        controller.willMove(toParent: nil)
        LoopsChatWebViewPool.shared.purge(key: config.webCacheKey)
    }
}
