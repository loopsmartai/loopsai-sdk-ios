import XCTest
@testable import LoopsAIAnalytics

final class RulesEngineTests: XCTestCase {

    private func rules(
        pageRules: [[String: Any]] = [],
        eventTriggers: [[String: Any]] = [],
        fieldExtractors: [[String: Any]] = []
    ) -> AnalyticsCollectorRules {
        var json: [String: Any] = ["enabled": true]
        if !pageRules.isEmpty { json["page_rules"] = pageRules }
        if !eventTriggers.isEmpty { json["event_triggers"] = eventTriggers }
        if !fieldExtractors.isEmpty { json["field_extractors"] = fieldExtractors }
        let config = AnalyticsCollectorConfig.parse(json)!
        return AnalyticsCollectorRules(config: config)
    }

    // MARK: - Config parse

    func testConfigParsesCollectorFields() {
        let config = AnalyticsCollectorConfig.parse([
            "enabled": true,
            "consent_mode": "explicit_opt_in",
            "capture_query": true,
            "idle_timeout_ms": 900_000,
            "platform_preset": "shopify",
            "endpoint": "https://ingest.test",
            "page_rules": [["page_type": "detail", "match_source": "url_path_prefix", "match_target": "/p"]],
        ])
        XCTAssertNotNil(config)
        XCTAssertEqual(config?.enabled, true)
        XCTAssertEqual(config?.consentMode, .explicitOptIn)
        XCTAssertEqual(config?.captureQuery, true)
        XCTAssertEqual(config?.idleTimeoutMs, 900_000)
        XCTAssertEqual(config?.platformPreset, .shopify)
        XCTAssertEqual(config?.endpoint, "https://ingest.test")
        XCTAssertEqual(config?.pageRules?.count, 1)
    }

    func testConfigRejectsMalformed() {
        XCTAssertNil(AnalyticsCollectorConfig.parse(["enabled": "yes"]))
        XCTAssertNil(AnalyticsCollectorConfig.parse([:]))
    }

    func testConfigParsesMobileAutoTrackToggles() {
        let config = AnalyticsCollectorConfig.parse([
            "enabled": true,
            "auto_track_screens": false,
            "auto_track_touches": true,
            "auto_hook_firebase": false,
        ])
        XCTAssertEqual(config?.autoTrackScreens, false)
        XCTAssertEqual(config?.autoTrackTouches, true)
        XCTAssertEqual(config?.autoHookFirebase, false)

        let absent = AnalyticsCollectorConfig.parse(["enabled": true])
        XCTAssertNil(absent?.autoTrackScreens)
        XCTAssertNil(absent?.autoTrackTouches)
        XCTAssertNil(absent?.autoHookFirebase)
    }

    func testRulesCapAt30() {
        let many = (0..<40).map { ["page_type": "t\($0)", "match_source": "url_path_contains", "match_target": "/\($0)"] }
        let r = rules(pageRules: many)
        XCTAssertEqual(r.pageRules.count, 30)
    }

    // MARK: - matchPageType

    func testPageTypeUrlPathContains() {
        let engine = RulesEngine(rules: rules(pageRules: [
            ["page_type": "detail", "match_source": "url_path_contains", "match_target": "product"],
        ]))
        XCTAssertEqual(engine.matchPageType(path: "/product/42", deepLinkURL: nil, classNames: [], identifiers: []), "detail")
        XCTAssertNil(engine.matchPageType(path: "/cart", deepLinkURL: nil, classNames: [], identifiers: []))
    }

    func testPageTypePrefixSegmentBoundary() {
        let engine = RulesEngine(rules: rules(pageRules: [
            ["page_type": "detail", "match_source": "url_path_prefix", "match_target": "/p"],
        ]))
        XCTAssertEqual(engine.matchPageType(path: "/p/42", deepLinkURL: nil, classNames: [], identifiers: []), "detail")
        XCTAssertEqual(engine.matchPageType(path: "/p", deepLinkURL: nil, classNames: [], identifiers: []), "detail")
        XCTAssertNil(engine.matchPageType(path: "/profile", deepLinkURL: nil, classNames: [], identifiers: []))
    }

    func testPageTypeQueryParam() {
        let engine = RulesEngine(rules: rules(pageRules: [
            ["page_type": "search", "match_source": "url_query_param", "match_target": "q"],
        ]))
        let url = URL(string: "shopapp://search?q=shoe")!
        XCTAssertEqual(engine.matchPageType(path: "/search", deepLinkURL: url, classNames: [], identifiers: []), "search")
        XCTAssertNil(engine.matchPageType(path: "/search", deepLinkURL: nil, classNames: [], identifiers: []))
    }

    func testPageTypeOverrideWins() {
        let engine = RulesEngine(rules: rules(pageRules: [
            ["page_type": "builtin-ish", "match_source": "url_path_contains", "match_target": "x"],
            ["page_type": "winner", "match_source": "url_path_contains", "match_target": "x", "priority": "override"],
        ]))
        XCTAssertEqual(engine.matchPageType(path: "/x", deepLinkURL: nil, classNames: [], identifiers: []), "winner")
    }

    func testPageTypeDomSources() {
        let engine = RulesEngine(rules: rules(pageRules: [
            ["page_type": "cart", "match_source": "dom_class_exists", "match_target": "cartvc"],
            ["page_type": "detail", "match_source": "dom_id_exists", "match_target": "product_title"],
        ]))
        XCTAssertEqual(engine.matchPageType(path: "/x", deepLinkURL: nil, classNames: ["CartVC"], identifiers: []), "cart")
        XCTAssertEqual(engine.matchPageType(path: "/x", deepLinkURL: nil, classNames: [], identifiers: ["product_title"]), "detail")
    }

    // MARK: - matchTouchEvent

    func testTouchTriggers() {
        let engine = RulesEngine(rules: rules(eventTriggers: [
            ["event": "add_to_cart", "trigger_type": "click_button_text", "value": "add to cart"],
            ["event": "begin_checkout", "trigger_type": "click_id_equals", "value": "checkout_btn"],
            ["event": "listing_item_click", "trigger_type": "click_class_contains", "value": "productcell"],
            ["event": "wishlist", "trigger_type": "click_data_attr_equals", "attr_name": "wish_btn", "value": "wish_btn"],
        ]))
        XCTAssertEqual(engine.matchTouchEvent(buttonText: "Add to Cart", identifier: nil, className: "UIButton"), "add_to_cart")
        XCTAssertEqual(engine.matchTouchEvent(buttonText: nil, identifier: "checkout_btn", className: "UIButton"), "begin_checkout")
        XCTAssertEqual(engine.matchTouchEvent(buttonText: nil, identifier: nil, className: "ProductCell"), "listing_item_click")
        XCTAssertNil(engine.matchTouchEvent(buttonText: "Buy now", identifier: nil, className: "UIButton"))
    }

    func testDataLayerEventMapping() {
        let engine = RulesEngine(rules: rules(eventTriggers: [
            ["event": "purchase_completed", "trigger_type": "datalayer_event_name", "value": "purchase"],
        ]))
        XCTAssertEqual(engine.matchDataLayerEvent(name: "purchase"), "purchase_completed")
        XCTAssertNil(engine.matchDataLayerEvent(name: "other"))
    }

    // MARK: - isOrderConfirmation

    func testOrderConfirmationUrlRule() {
        let engine = RulesEngine(rules: rules(eventTriggers: [
            ["event": "purchase_completed", "trigger_type": "confirm_url_contains", "value": "siparis-onay"],
        ]))
        XCTAssertTrue(engine.isOrderConfirmation(path: "/siparis-onay/123", headingTexts: []))
        XCTAssertFalse(engine.isOrderConfirmation(path: "/cart", headingTexts: []))
    }

    func testOrderConfirmationHeadingGate() {
        let engine = RulesEngine(rules: rules(eventTriggers: [
            ["event": "purchase_completed", "trigger_type": "confirm_heading_contains", "value": "siparişiniz"],
        ]))
        XCTAssertTrue(engine.isOrderConfirmation(path: "/x", headingTexts: ["Siparişiniz Alındı"]))
        XCTAssertFalse(engine.isOrderConfirmation(path: "/x", headingTexts: ["Sepetiniz"]))
    }

    func testOrderConfirmationFailureHeadingVetoes() {
        let engine = RulesEngine(rules: rules(eventTriggers: [
            ["event": "purchase_completed", "trigger_type": "confirm_url_contains", "value": "order"],
        ]))
        XCTAssertFalse(engine.isOrderConfirmation(
            path: "/order/1",
            headingTexts: ["Ödeme Başarısız", "Payment failed"]
        ))
    }

    func testOrderConfirmationNoRulesNoFire() {
        let engine = RulesEngine(rules: rules())
        XCTAssertFalse(engine.isOrderConfirmation(path: "/thank-you", headingTexts: ["Order received"]))
    }

    // MARK: - extractFields

    func testExtractFieldsPathAndQuery() {
        let engine = RulesEngine(rules: rules(fieldExtractors: [
            ["target_field": "product_code", "source_type": "url_path_segment", "key": "last"],
            ["target_field": "gclid", "source_type": "url_query_param", "key": "gclid"],
            ["target_field": "tx", "source_type": "datalayer_path", "key": "ecommerce.transaction_id"],
        ]))
        let url = URL(string: "shopapp://x?gclid=g1")!
        let out = engine.extractFields(
            path: "/p/ABC-42",
            deepLinkURL: url,
            datalayerEvent: ["ecommerce": ["transaction_id": "tx-9"]]
        )
        XCTAssertEqual(out["product_code"], "ABC-42")
        XCTAssertEqual(out["gclid"], "g1")
        XCTAssertEqual(out["tx"], "tx-9")
    }
}
