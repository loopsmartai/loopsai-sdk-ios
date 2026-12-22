import Foundation

public enum LoopsCartOperation: String, Sendable, Equatable, CaseIterable {
    case addToCart
    case removeFromCart
    case updateQuantity
    case getCart
}

public enum LoopsCartReason: String, Sendable, Equatable, CaseIterable {
    case notSupported = "NOT_SUPPORTED"
    case outOfStock = "OUT_OF_STOCK"
    case invalidVariant = "INVALID_VARIANT"
    case invalidQuantity = "INVALID_QUANTITY"
    case maxQuantity = "MAX_QUANTITY"
    case productNotAvailable = "PRODUCT_NOT_AVAILABLE"
    case unknownError = "UNKNOWN_ERROR"
}

public struct LoopsCartRequest: Sendable, Equatable {
    public let requestId: String
    public let operation: LoopsCartOperation
    public let productCode: String?
    public let quantity: Int?

    public init(requestId: String, operation: LoopsCartOperation, productCode: String? = nil, quantity: Int? = nil) {
        self.requestId = requestId
        self.operation = operation
        self.productCode = productCode
        self.quantity = quantity
    }
}

public struct LoopsCartItem: Sendable, Equatable {
    public var productCode: String
    public var quantity: Int
    public var name: String? = nil
    public var imageUrl: String? = nil
    public var size: String? = nil
    public var color: String? = nil
    public var unitPrice: Double? = nil
    public var lineTotal: Double? = nil
    public var currency: String? = nil
    public var productUrl: String? = nil
    public var brand: String? = nil
    public var itemGroupId: String? = nil
    public var category: String? = nil
    public var category2: String? = nil
    public var category3: String? = nil
    public var category4: String? = nil
    public var category5: String? = nil
    public var discount: Double? = nil
    public var affiliation: String? = nil
    public var coupon: String? = nil

    public init(
        productCode: String,
        quantity: Int,
        name: String? = nil,
        imageUrl: String? = nil,
        size: String? = nil,
        color: String? = nil,
        unitPrice: Double? = nil,
        lineTotal: Double? = nil,
        currency: String? = nil,
        productUrl: String? = nil,
        brand: String? = nil,
        itemGroupId: String? = nil,
        category: String? = nil,
        category2: String? = nil,
        category3: String? = nil,
        category4: String? = nil,
        category5: String? = nil,
        discount: Double? = nil,
        affiliation: String? = nil,
        coupon: String? = nil
    ) {
        self.productCode = productCode
        self.quantity = quantity
        self.name = name
        self.imageUrl = imageUrl
        self.size = size
        self.color = color
        self.unitPrice = unitPrice
        self.lineTotal = lineTotal
        self.currency = currency
        self.productUrl = productUrl
        self.brand = brand
        self.itemGroupId = itemGroupId
        self.category = category
        self.category2 = category2
        self.category3 = category3
        self.category4 = category4
        self.category5 = category5
        self.discount = discount
        self.affiliation = affiliation
        self.coupon = coupon
    }

    internal func toPayload() -> [String: Any] {
        var payload: [String: Any] = ["productCode": productCode, "quantity": quantity]
        if let name { payload["name"] = name }
        if let imageUrl { payload["imageUrl"] = imageUrl }
        if let size { payload["size"] = size }
        if let color { payload["color"] = color }
        if let unitPrice { payload["unitPrice"] = unitPrice }
        if let lineTotal { payload["lineTotal"] = lineTotal }
        if let currency { payload["currency"] = currency }
        if let productUrl { payload["productUrl"] = productUrl }
        if let brand { payload["brand"] = brand }
        if let itemGroupId { payload["itemGroupId"] = itemGroupId }
        if let category { payload["category"] = category }
        if let category2 { payload["category2"] = category2 }
        if let category3 { payload["category3"] = category3 }
        if let category4 { payload["category4"] = category4 }
        if let category5 { payload["category5"] = category5 }
        if let discount { payload["discount"] = discount }
        if let affiliation { payload["affiliation"] = affiliation }
        if let coupon { payload["coupon"] = coupon }
        return payload
    }
}

public struct LoopsCartSnapshot: Sendable, Equatable {
    public var items: [LoopsCartItem]
    public var itemCount: Int? = nil
    public var subtotal: Double? = nil
    public var total: Double? = nil
    public var currency: String? = nil
    public var cartUrl: String? = nil
    public var checkoutUrl: String? = nil

    public init(
        items: [LoopsCartItem],
        itemCount: Int? = nil,
        subtotal: Double? = nil,
        total: Double? = nil,
        currency: String? = nil,
        cartUrl: String? = nil,
        checkoutUrl: String? = nil
    ) {
        self.items = items
        self.itemCount = itemCount
        self.subtotal = subtotal
        self.total = total
        self.currency = currency
        self.cartUrl = cartUrl
        self.checkoutUrl = checkoutUrl
    }

    internal func toPayload() -> [String: Any] {
        var payload: [String: Any] = ["items": items.map { $0.toPayload() }]
        if let itemCount { payload["itemCount"] = itemCount }
        if let subtotal { payload["subtotal"] = subtotal }
        if let total { payload["total"] = total }
        if let currency { payload["currency"] = currency }
        if let cartUrl { payload["cartUrl"] = cartUrl }
        if let checkoutUrl { payload["checkoutUrl"] = checkoutUrl }
        return payload
    }
}

public struct LoopsCartResult: Sendable, Equatable {
    public let requestId: String
    public let success: Bool
    public let reason: LoopsCartReason?
    public let cart: LoopsCartSnapshot?

    public init(requestId: String, success: Bool, reason: LoopsCartReason? = nil, cart: LoopsCartSnapshot? = nil) {
        self.requestId = requestId
        self.success = success
        self.reason = reason
        self.cart = cart
    }

    public static func success(requestId: String, cart: LoopsCartSnapshot? = nil) -> LoopsCartResult {
        LoopsCartResult(requestId: requestId, success: true, cart: cart)
    }

    public static func failure(requestId: String, reason: LoopsCartReason, cart: LoopsCartSnapshot? = nil) -> LoopsCartResult {
        LoopsCartResult(requestId: requestId, success: false, reason: reason, cart: cart)
    }
}

public protocol LoopsAICartHandler: AnyObject {
    func loopsAIChat(
        _ request: LoopsCartRequest,
        completion: @escaping @Sendable (LoopsCartResult) -> Void
    )
}

final class CartReplyGuard: @unchecked Sendable {
    private let lock = NSLock()
    private var replied = false

    func claim() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if replied { return false }
        replied = true
        return true
    }
}
