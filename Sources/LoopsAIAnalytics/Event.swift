import Foundation

/// Loops AI Analytics wire types — the event envelope and its typed payload
/// shapes. Single source of truth for what a native app event looks like on
/// the wire: one event per `POST {api_base_url}/v1/z/m`, empty fields omitted.
///
/// `site_visitor_id` / `site_session_id` keep their wire names — "site_" is
/// historical, meaning "the emitting surface's id", not literally a website.

// MARK: - Envelope

struct AnalyticsEvent {
    var eventId: String
    var name: String
    /// `app_ios` for this module; kept as a field so the envelope is
    /// platform-explicit on the wire.
    var source: String
    /// ISO 8601 with fractional seconds (`2026-10-13T12:00:00.000Z`).
    var occurredAt: String
    var agentId: String
    var siteVisitorId: String
    var siteSessionId: String
    /// App screen route — sanitized, `/`-prefixed, no query/hash.
    var path: String
    var anonUserId: String?
    var conversationId: String?
    /// Native context (app/device/os). Web doesn't send this field.
    var context: AnalyticsContext?
    var properties: [String: Any]

    /// Wire object with web-parity `compact` semantics: nil / empty dict /
    /// empty array fields are dropped, `false` and `0` kept.
    func wireObject() -> [String: Any] {
        var out: [String: Any] = [
            "event_id": eventId,
            "name": name,
            "source": source,
            "occurred_at": occurredAt,
            "agent_id": agentId,
            "site_visitor_id": siteVisitorId,
            "site_session_id": siteSessionId,
            "path": path
        ]
        out["properties"] = properties
        if let anonUserId, !anonUserId.isEmpty { out["anon_user_id"] = anonUserId }
        if let conversationId, !conversationId.isEmpty { out["conversation_id"] = conversationId }
        if let context {
            let c = context.wireObject()
            if !c.isEmpty { out["context"] = c }
        }
        return out
    }
}

// MARK: - Native context

/// Device/app facts the web gets from UA/headers; native sends explicitly.
struct AnalyticsContext: Sendable {
    var appVersion: String?
    var device: String?
    var osVersion: String?
    var locale: String?

    init(
        appVersion: String? = nil,
        device: String? = nil,
        osVersion: String? = nil,
        locale: String? = nil
    ) {
        self.appVersion = appVersion
        self.device = device
        self.osVersion = osVersion
        self.locale = locale
    }

    func wireObject() -> [String: Any] {
        var out: [String: Any] = [:]
        if let v = appVersion { out["app_version"] = v }
        if let v = device { out["device"] = v }
        if let v = osVersion { out["os_version"] = v }
        if let v = locale { out["locale"] = v }
        return out
    }
}

// MARK: - Client context (Search API join)

/// Read-only session snapshot for the host's own backend calls (Search API
/// and friends) so server-side queries join the same analytics session.
public struct LoopsAIAnalyticsClientContext: Sendable, Equatable {
    /// `site_visitor_id`.
    public let id: String
    /// `site_session_id`.
    public let sessionId: String
    /// Widget anon user id, when a chat session is known.
    public let userId: String?
}

// MARK: - Item shapes (mirror web types.ts)

/// Visible product on a listing/search surface.
public struct AnalyticsListItem {
    public var productId: String
    public var itemId: String?
    public var productMainId: String?
    public var sku: String?
    public var name: String?
    public var category: String?
    public var brand: String?
    public var variant: String?
    public var position: Int?
    public var price: Double?
    public var currency: String?

    public init(
        productId: String,
        itemId: String? = nil,
        productMainId: String? = nil,
        sku: String? = nil,
        name: String? = nil,
        category: String? = nil,
        brand: String? = nil,
        variant: String? = nil,
        position: Int? = nil,
        price: Double? = nil,
        currency: String? = nil
    ) {
        self.productId = productId
        self.itemId = itemId
        self.productMainId = productMainId
        self.sku = sku
        self.name = name
        self.category = category
        self.brand = brand
        self.variant = variant
        self.position = position
        self.price = price
        self.currency = currency
    }
}

/// Product on a detail screen.
public struct AnalyticsDetailItem {
    public var productId: String
    public var itemId: String?
    public var productMainId: String?
    public var sku: String?
    public var name: String?
    public var category: String?
    public var brand: String?
    public var variant: String?
    public var price: Double?
    public var currency: String?

    public init(
        productId: String,
        itemId: String? = nil,
        productMainId: String? = nil,
        sku: String? = nil,
        name: String? = nil,
        category: String? = nil,
        brand: String? = nil,
        variant: String? = nil,
        price: Double? = nil,
        currency: String? = nil
    ) {
        self.productId = productId
        self.itemId = itemId
        self.productMainId = productMainId
        self.sku = sku
        self.name = name
        self.category = category
        self.brand = brand
        self.variant = variant
        self.price = price
        self.currency = currency
    }
}

/// Cart / checkout / purchase line.
public struct AnalyticsLineItem {
    public var productId: String
    public var itemId: String?
    public var productMainId: String?
    public var sku: String?
    public var name: String?
    public var category: String?
    public var brand: String?
    public var variant: String?
    public var quantity: Int
    public var price: Double?
    public var currency: String?

    public init(
        productId: String,
        itemId: String? = nil,
        productMainId: String? = nil,
        sku: String? = nil,
        name: String? = nil,
        category: String? = nil,
        brand: String? = nil,
        variant: String? = nil,
        quantity: Int,
        price: Double? = nil,
        currency: String? = nil
    ) {
        self.productId = productId
        self.itemId = itemId
        self.productMainId = productMainId
        self.sku = sku
        self.name = name
        self.category = category
        self.brand = brand
        self.variant = variant
        self.quantity = quantity
        self.price = price
        self.currency = currency
    }
}

// MARK: - Screen context (screen_view.properties.screen_context)

/// Compact per-screen payload — mirrors web `page_context` kinds.
public enum AnalyticsScreenContext {
    case listing(category: String? = nil, resultCount: Int? = nil, items: [AnalyticsListItem])
    case detail(item: AnalyticsDetailItem?)
    case cart(items: [AnalyticsLineItem], cartTotal: Double? = nil, currency: String? = nil)
    case checkout(items: [AnalyticsLineItem], cartTotal: Double? = nil, currency: String? = nil)
    case search(queryLength: Int? = nil, resultCount: Int? = nil, items: [AnalyticsListItem])
}

// MARK: - Item → wire helpers

extension AnalyticsListItem {
    func wireObject() -> [String: Any] {
        var out: [String: Any] = [:]
        if let v = Sanitizer.safeProductCode(productId, max: 120) { out["product_id"] = v }
        if let v = Sanitizer.safeProductCode(itemId, max: 120) { out["item_id"] = v }
        if let v = Sanitizer.safeProductCode(productMainId, max: 120) { out["product_main_id"] = v }
        if let v = Sanitizer.safeProductCode(sku, max: 120) { out["sku"] = v }
        if let v = Sanitizer.safeText(name, max: 200) { out["name"] = v }
        if let v = Sanitizer.safeText(category, max: 80) { out["category"] = v }
        if let v = Sanitizer.safeText(brand, max: 80) { out["brand"] = v }
        if let v = Sanitizer.safeText(variant, max: 80) { out["variant"] = v }
        if let position { out["position"] = position }
        if let price { out["price"] = price }
        if let v = Sanitizer.normalizeCurrency(currency) { out["currency"] = v }
        return out
    }
}

extension AnalyticsDetailItem {
    func wireObject() -> [String: Any] {
        var out: [String: Any] = [:]
        if let v = Sanitizer.safeProductCode(productId, max: 120) { out["product_id"] = v }
        if let v = Sanitizer.safeProductCode(itemId, max: 120) { out["item_id"] = v }
        if let v = Sanitizer.safeProductCode(productMainId, max: 120) { out["product_main_id"] = v }
        if let v = Sanitizer.safeProductCode(sku, max: 120) { out["sku"] = v }
        if let v = Sanitizer.safeText(name, max: 200) { out["name"] = v }
        if let v = Sanitizer.safeText(category, max: 80) { out["category"] = v }
        if let v = Sanitizer.safeText(brand, max: 80) { out["brand"] = v }
        if let v = Sanitizer.safeText(variant, max: 80) { out["variant"] = v }
        if let price { out["price"] = price }
        if let v = Sanitizer.normalizeCurrency(currency) { out["currency"] = v }
        return out
    }

    /// The best validated identifier for this item (`safeProductCode`
    /// parity) — never the raw unsanitized field.
    var safeProductId: String? {
        Sanitizer.safeProductCode(productMainId, max: 120)
            ?? Sanitizer.safeProductCode(itemId, max: 120)
            ?? Sanitizer.safeProductCode(productId, max: 120)
    }
}

extension AnalyticsLineItem {
    func wireObject() -> [String: Any] {
        var out: [String: Any] = ["quantity": quantity]
        if let v = Sanitizer.safeProductCode(productId, max: 120) { out["product_id"] = v }
        if let v = Sanitizer.safeProductCode(itemId, max: 120) { out["item_id"] = v }
        if let v = Sanitizer.safeProductCode(productMainId, max: 120) { out["product_main_id"] = v }
        if let v = Sanitizer.safeProductCode(sku, max: 120) { out["sku"] = v }
        if let v = Sanitizer.safeText(name, max: 200) { out["name"] = v }
        if let v = Sanitizer.safeText(category, max: 80) { out["category"] = v }
        if let v = Sanitizer.safeText(brand, max: 80) { out["brand"] = v }
        if let v = Sanitizer.safeText(variant, max: 80) { out["variant"] = v }
        if let price { out["price"] = price }
        if let v = Sanitizer.normalizeCurrency(currency) { out["currency"] = v }
        return out
    }

    /// The best validated identifier for this line (`safeProductCode`
    /// parity) — never the raw unsanitized field.
    var safeProductId: String? {
        Sanitizer.safeProductCode(productMainId, max: 120)
            ?? Sanitizer.safeProductCode(itemId, max: 120)
            ?? Sanitizer.safeProductCode(productId, max: 120)
    }
}

extension AnalyticsScreenContext {
    static let maxCapturedItems = 20

    func wireObject() -> [String: Any] {
        switch self {
        case .listing(let category, let resultCount, let items):
            var out: [String: Any] = ["kind": "listing", "items": items.prefix(Self.maxCapturedItems).map { $0.wireObject() }]
            if let v = Sanitizer.safeText(category, max: 80) { out["category"] = v }
            if let resultCount { out["result_count"] = resultCount }
            return out
        case .detail(let item):
            var out: [String: Any] = ["kind": "detail"]
            if let item { out["item"] = item.wireObject() }
            return out
        case .cart(let items, let cartTotal, let currency):
            var out: [String: Any] = ["kind": "cart", "items": items.prefix(Self.maxCapturedItems).map { $0.wireObject() }]
            if let cartTotal { out["cart_total"] = cartTotal }
            if let v = Sanitizer.normalizeCurrency(currency) { out["currency"] = v }
            return out
        case .checkout(let items, let cartTotal, let currency):
            var out: [String: Any] = ["kind": "checkout", "items": items.prefix(Self.maxCapturedItems).map { $0.wireObject() }]
            if let cartTotal { out["cart_total"] = cartTotal }
            if let v = Sanitizer.normalizeCurrency(currency) { out["currency"] = v }
            return out
        case .search(let queryLength, let resultCount, let items):
            var out: [String: Any] = ["kind": "search", "items": items.prefix(Self.maxCapturedItems).map { $0.wireObject() }]
            if let queryLength { out["query_length"] = queryLength }
            if let resultCount { out["result_count"] = resultCount }
            return out
        }
    }
}
