import Foundation

/// Session product memory — widget ↔ native catalog bridge.
///
/// Products surfaced by the widget (`view_item_list`, `product_card_click`,
/// `vto_generate_success` items) and host signals (`updateProductContext`,
/// `openProduct`, `openExternalUrl` bridge data) are kept in an in-memory
/// per-session map so the native touch resolver can attribute a tapped
/// add-to-cart/wishlist control to a concrete product even when the screen
/// context is a listing.
///
/// Memory only — nothing is persisted; cleared on consent revoke.
public final class ProductCatalog: @unchecked Sendable {
    public static let shared = ProductCatalog()

    private static let maxEntries = 100

    private var items: [String: [String: Any]] = [:]
    private var order: [String] = []
    private let queue = DispatchQueue(label: "com.loopsai.analytics.catalog")

    /// Store product-shaped dicts (`items[]`, `item`, or a single-product
    /// property bag). `product_id`/`item_id`/`product_main_id`/`sku` keys
    /// identify the product; `variant_ids` ride along on the stored entry.
    public func remember(properties: [String: Any]) {
        queue.sync {
            if let arr = properties["items"] as? [[String: Any]] {
                for dict in arr.prefix(20) { store(dict) }
            }
            if let dict = properties["item"] as? [String: Any] { store(dict) }
            store(properties)
        }
    }

    public func remember(productId: String, fields: [String: Any]) {
        queue.sync {
            var merged = fields
            merged["product_id"] = productId
            store(merged)
        }
    }

    private static let codeKeys: Set<String> = ["product_id", "item_id", "product_main_id", "sku"]
    private static let textKeys: Set<String> = [
        "name", "item_name", "category", "item_category", "brand", "item_brand",
        "variant", "item_variant",
    ]
    private static let numberKeys: Set<String> = ["position", "index", "price"]

    /// Per-key sanitization, not just a key allowlist — an allowed key with
    /// a PII-shaped value (e.g. `item_name: "buyer@example.com"` from an
    /// untrusted widget payload) must still be dropped before it can ride
    /// along in a `sanitize: false` `items_inferred` fallback.
    private func store(_ dict: [String: Any]) {
        guard let pid = Self.productId(in: dict), !pid.isEmpty else { return }
        var entry = items[pid] ?? [:]
        for (k, v) in dict {
            if v is NSNull { continue }
            if Self.codeKeys.contains(k) {
                if let safe = Sanitizer.safeProductCode(v, max: 120) { entry[k] = safe }
            } else if Self.textKeys.contains(k) {
                if let safe = Sanitizer.safeText(v, max: 200) { entry[k] = safe }
            } else if Self.numberKeys.contains(k) {
                if let n = v as? NSNumber, n.doubleValue.isFinite { entry[k] = n }
            } else if k == "currency" {
                if let c = Sanitizer.normalizeCurrency(v as? String) { entry[k] = c }
            } else if k == "variant_ids", let arr = v as? [Any] {
                let safeIds = arr.compactMap { Sanitizer.safeProductCode($0, max: 120) }
                if !safeIds.isEmpty { entry[k] = safeIds }
            }
        }
        if entry["product_id"] == nil, let safePid = Sanitizer.safeProductCode(pid, max: 120) {
            entry["product_id"] = safePid
        }
        items[pid] = entry
        if !order.contains(pid) {
            order.append(pid)
            if order.count > Self.maxEntries, let evict = order.first {
                order.removeFirst()
                items.removeValue(forKey: evict)
            }
        }
    }

    func lookup(productId: String) -> [String: Any]? {
        queue.sync { items[productId] }
    }

    /// First catalog product whose id/name appears in the candidates —
    /// the touch resolver's cell/card attribution path.
    func firstMatch(candidates: [String]) -> [String: Any]? {
        queue.sync {
            let lowered = candidates.map { $0.lowercased() }
            for pid in order.reversed() {
                guard let entry = items[pid] else { continue }
                if lowered.contains(pid.lowercased()) { return entry }
                if let name = (entry["item_name"] ?? entry["name"]) as? String,
                   lowered.contains(name.lowercased()) { return entry }
            }
            return nil
        }
    }

    func clear() {
        queue.sync {
            items.removeAll()
            order.removeAll()
        }
    }

    static func productId(in dict: [String: Any]) -> String? {
        for key in ["product_id", "item_id", "product_main_id", "sku"] {
            if let s = dict[key] as? String, !s.isEmpty { return s }
        }
        return nil
    }
}
