import XCTest
@testable import LoopsAIAnalytics

final class SanitizerTests: XCTestCase {

    // MARK: - boundedString / safeCode

    func testBoundedStringTrimsAndBounds() {
        XCTAssertEqual(Sanitizer.boundedString("  hello  "), "hello")
        XCTAssertEqual(Sanitizer.boundedString("abc", max: 2), "ab")
        XCTAssertNil(Sanitizer.boundedString("   "))
        XCTAssertNil(Sanitizer.boundedString(42))
        XCTAssertNil(Sanitizer.boundedString(nil))
    }

    func testSafeCodeDropsEmailsAndLongDigits() {
        XCTAssertEqual(Sanitizer.safeCode("option-a"), "option-a")
        XCTAssertNil(Sanitizer.safeCode("user@example.com"))
        XCTAssertNil(Sanitizer.safeCode("+90 532 111 22 33"))
        XCTAssertNil(Sanitizer.safeCode("123456789012"))
    }

    // MARK: - sanitizePath

    func testPathStripsQueryAndHash() {
        XCTAssertEqual(Sanitizer.sanitizePath("/products/42?utm=x#frag"), "/products/42")
    }

    func testPathRedactsNumericAndUuidSegments() {
        XCTAssertEqual(Sanitizer.sanitizePath("/orders/123456"), "/orders/:redacted")
        // `u` is a sensitive route key — everything after it is redacted too.
        XCTAssertEqual(
            Sanitizer.sanitizePath("/u/550e8400-e29b-41d4-a716-446655440000/x"),
            "/u/:redacted/:redacted"
        )
        XCTAssertEqual(
            Sanitizer.sanitizePath("/users/550e8400-e29b-41d4-a716-446655440000"),
            "/users/:redacted"
        )
    }

    func testPathSensitiveKeyRedactsRest() {
        XCTAssertEqual(
            Sanitizer.sanitizePath("/account/orders/123456/details"),
            "/account/:redacted/:redacted/:redacted"
        )
    }

    func testPathAddsLeadingSlashAndAcceptsBarePaths() {
        XCTAssertEqual(Sanitizer.sanitizePath("products/shoes"), "/products/shoes")
        XCTAssertEqual(Sanitizer.sanitizePath("/"), "/")
    }

    func testPathStripsSchemeAndHost() {
        XCTAssertEqual(Sanitizer.sanitizePath("https://shop.com/cart?x=1"), "/cart")
    }

    func testPathKeepsShortProductSlugs() {
        XCTAssertEqual(Sanitizer.sanitizePath("/p/leather-jacket"), "/p/leather-jacket")
    }

    // MARK: - ids / names

    func testIsSafeId() {
        XCTAssertTrue(Sanitizer.isSafeId("abc-123_X"))
        XCTAssertFalse(Sanitizer.isSafeId(""))
        XCTAssertFalse(Sanitizer.isSafeId(nil))
        XCTAssertFalse(Sanitizer.isSafeId("a b c"))
        XCTAssertFalse(Sanitizer.isSafeId("__proto__"))
        XCTAssertFalse(Sanitizer.isSafeId(String(repeating: "a", count: 129)))
    }

    func testIsUuid() {
        XCTAssertTrue(Sanitizer.isUuid("550e8400-e29b-41d4-a716-446655440000"))
        XCTAssertFalse(Sanitizer.isUuid("550e8400e29b41d4a716446655440000"))
        XCTAssertFalse(Sanitizer.isUuid("hello"))
        XCTAssertFalse(Sanitizer.isUuid(nil))
    }

    func testSanitizeEventName() {
        XCTAssertEqual(Sanitizer.sanitizeEventName(" add_to_cart "), "add_to_cart")
        XCTAssertNil(Sanitizer.sanitizeEventName(""))
        XCTAssertNil(Sanitizer.sanitizeEventName("bad name"))
        XCTAssertNil(Sanitizer.sanitizeEventName(String(repeating: "a", count: 81)))
    }

    // MARK: - transaction id

    func testNormalizeTransactionId() {
        XCTAssertEqual(Sanitizer.normalizeTransactionId(" #1001 "), "1001")
        XCTAssertEqual(Sanitizer.normalizeTransactionId("##42"), "42")
        XCTAssertNil(Sanitizer.normalizeTransactionId("user@example.com"))
        XCTAssertNil(Sanitizer.normalizeTransactionId("   "))
        XCTAssertNil(Sanitizer.normalizeTransactionId(nil))
    }

    // MARK: - currency / numbers

    func testNormalizeCurrency() {
        XCTAssertEqual(Sanitizer.normalizeCurrency("try"), "TRY")
        XCTAssertEqual(Sanitizer.normalizeCurrency(" USD "), "USD")
        XCTAssertNil(Sanitizer.normalizeCurrency("US"))
        XCTAssertNil(Sanitizer.normalizeCurrency("USDT"))
        XCTAssertNil(Sanitizer.normalizeCurrency(123))
    }

    func testParseNumberLocales() {
        XCTAssertEqual(Sanitizer.parseNumber("1.499,90 TL"), 1499.90)
        XCTAssertEqual(Sanitizer.parseNumber("1,499.90"), 1499.90)
        XCTAssertEqual(Sanitizer.parseNumber("999,95"), 999.95)
        XCTAssertEqual(Sanitizer.parseNumber("999.95"), 999.95)
        XCTAssertEqual(Sanitizer.parseNumber("1.234"), 1234)
        XCTAssertEqual(Sanitizer.parseNumber(42), 42)
        XCTAssertNil(Sanitizer.parseNumber("abc"))
        XCTAssertNil(Sanitizer.parseNumber(nil))
    }

    // MARK: - compact

    func testCompactDropsNullsAndEmpties() {
        let out = Sanitizer.compact([
            "a": 1,
            "b": NSNull(),
            "c": [String: Any](),
            "d": [Any](),
            "e": ["x": NSNull()],
            "f": false,
            "g": 0,
        ]) as? [String: Any]
        XCTAssertEqual(out?["a"] as? Int, 1)
        XCTAssertEqual(out?["f"] as? Bool, false)
        XCTAssertEqual(out?["g"] as? Int, 0)
        XCTAssertNil(out?["b"])
        XCTAssertNil(out?["c"])
        XCTAssertNil(out?["d"])
        XCTAssertNil(out?["e"])
    }

    // MARK: - sanitizeProperties

    func testPropsDropDenyKeys() {
        let out = Sanitizer.sanitizeProperties([
            "email": "a@b.com",
            "phone": "555",
            "password": "x",
            "user_address": "street",
            "card": "4111",
            "product_id": "p1",
        ])
        XCTAssertEqual(out["product_id"] as? String, "p1")
        XCTAssertNil(out["email"])
        XCTAssertNil(out["phone"])
        XCTAssertNil(out["password"])
        XCTAssertNil(out["user_address"])
        XCTAssertNil(out["card"])
    }

    func testPropsCamelCaseDelimitedBeforeDenyCheck() {
        let out = Sanitizer.sanitizeProperties([
            "firstName": "x",
            "shippingAddress": "y",
            "productId": "p1",
        ])
        XCTAssertNil(out["firstName"])
        XCTAssertNil(out["shippingAddress"])
        XCTAssertEqual(out["productId"] as? String, "p1")
    }

    func testPropsKeepSafeNameKeys() {
        let out = Sanitizer.sanitizeProperties([
            "item_name": "Shoe",
            "item_list_name": "Home",
            "name": "dropped",
        ])
        XCTAssertEqual(out["item_name"] as? String, "Shoe")
        XCTAssertEqual(out["item_list_name"] as? String, "Home")
        XCTAssertNil(out["name"])
    }

    func testPropsCountKeysKept() {
        let out = Sanitizer.sanitizeProperties([
            "query_length": 5,
            "result_count": 3,
            "search_term": "deny",
        ])
        XCTAssertEqual(out["query_length"] as? Int, 5)
        XCTAssertEqual(out["result_count"] as? Int, 3)
        XCTAssertNil(out["search_term"])
    }

    func testPropsDropNestedObjectsAndArrays() {
        let out = Sanitizer.sanitizeProperties([
            "meta": ["a": 1],
            "tags": ["x"],
            "product_id": "p1",
        ])
        XCTAssertEqual(out.count, 1)
        XCTAssertEqual(out["product_id"] as? String, "p1")
    }

    func testPropsDropEmailAndPhoneShapedValues() {
        let out = Sanitizer.sanitizeProperties([
            "ref": "user@example.com",
            "code": "5321112233",
            "sku": "ABC-123",
        ])
        XCTAssertNil(out["ref"])
        XCTAssertNil(out["code"])
        XCTAssertEqual(out["sku"] as? String, "ABC-123")
    }

    func testPropsSafeIdKeysAllowLongDigits() {
        let out = Sanitizer.sanitizeProperties([
            "product_id": "8680001234567",
            "transaction_id": "1001234567",
        ])
        XCTAssertEqual(out["product_id"] as? String, "8680001234567")
        XCTAssertEqual(out["transaction_id"] as? String, "1001234567")
    }

    func testItemsCleanedAndTruncated() {
        let items = (0..<25).map { ["product_id": "p\($0)", "email": "x@y.z", "price": Double($0)] as [String: Any] }
        let out = Sanitizer.sanitizeProperties(["items": items])
        let cleaned = out["items"] as? [[String: Any]]
        XCTAssertEqual(cleaned?.count, 20)
        XCTAssertEqual(out["items_truncated"] as? Bool, true)
        XCTAssertEqual(cleaned?.first?["product_id"] as? String, "p0")
        XCTAssertEqual(cleaned?.first?["price"] as? Double, 0)
        XCTAssertNil(cleaned?.first?["email"])
    }

    func testItemsKeepVariantIdsAndMapItemCategory() {
        let out = Sanitizer.sanitizeProperties([
            "items": [[
                "product_id": "p1",
                "item_category": "Shoes",
                "variant_ids": ["v1", "v2", "bad id!", "v1"],
            ]],
        ])
        let item = (out["items"] as? [[String: Any]])?.first
        XCTAssertEqual(item?["category"] as? String, "Shoes")
        XCTAssertEqual(item?["variant_ids"] as? [String], ["v1", "v2"])
    }

    func testItemsNonDictRowsDropped() {
        let out = Sanitizer.sanitizeProperties([
            "items": ["x", 42, ["product_id": "p1"]],
        ])
        let items = out["items"] as? [[String: Any]]
        XCTAssertEqual(items?.count, 1)
        XCTAssertEqual(items?.first?["product_id"] as? String, "p1")
    }

    func testPropsForbiddenKeysDropped() {
        let out = Sanitizer.sanitizeProperties([
            "__proto__": "x",
            "constructor": "y",
            "ok": 1,
        ])
        XCTAssertEqual(out.count, 1)
        XCTAssertEqual(out["ok"] as? Int, 1)
    }

    func testOversizedPropsDropItemsThenTruncate() {
        // Each item survives cleaning (strings cap at 120 chars); 20 items ×
        // ~10 keys × 120 chars ≈ 24 KB > the 8 KB props budget → `items` is
        // dropped first, the rest stays.
        let big = String(repeating: "x", count: 120)
        let items = (0..<20).map { i -> [String: Any] in
            var item: [String: Any] = ["product_id": "p\(i)"]
            for j in 0..<10 { item["f\(j)"] = big }
            return item
        }
        let out = Sanitizer.sanitizeProperties(["items": items, "ok": 1])
        XCTAssertNil(out["items"])
        XCTAssertEqual(out["ok"] as? Int, 1)
    }

    // MARK: - enforcePropKeyBudget

    func testPropKeyBudgetKeepsEssentials() {
        var props: [String: Any] = ["items": [["a": 1]], "items_truncated": true]
        for i in 0..<70 { props["k\(i)"] = i }
        let out = Sanitizer.enforcePropKeyBudget(props)
        XCTAssertEqual(out.count, 60)
        XCTAssertNotNil(out["items"])
        XCTAssertNotNil(out["items_truncated"])
    }

    func testPropKeyBudgetPassThroughUnderLimit() {
        let props: [String: Any] = ["a": 1, "b": 2]
        XCTAssertEqual(Sanitizer.enforcePropKeyBudget(props).count, 2)
    }
}
