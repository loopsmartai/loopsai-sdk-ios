import Foundation

/// 5-layer dedup engine — port of web `dom/dedup.ts`.
///
/// Purpose: keep the same user action from reaching Loops AI Analytics twice
/// via multiple channels (native touch fallback, LoopsAnalyticsDispatcher,
/// Firebase hook, widget mirror). "Consumable" queries delete the marker on
/// first match so back-to-back repeats count separately.
final class Dedup: @unchecked Sendable {
    static let shared = Dedup()

    /// All windows are milliseconds — `now` returns epoch ms.
    static let domWindowMs: TimeInterval = 3_000
    static let widgetActionWindowMs: TimeInterval = 3_000
    static let searchWindowMs: TimeInterval = 10_000
    static let checkoutWindowMs: TimeInterval = 2_000
    private static let widgetCartAny = "__cart_any__"
    private static let cleanupThreshold = 500

    /// Injectable clock (ms) for tests.
    var now: () -> TimeInterval = { Date().timeIntervalSince1970 * 1000 }

    private let queue = DispatchQueue(label: "com.loopsai.analytics.dedup")

    // MARK: - 1) DOM/touch fallback fires (3s, consumable)

    private var recentDomFires: [String: [TimeInterval]] = [:]

    func markDomFire(name: String, productId: String) {
        queue.sync {
            let k = "\(name):\(productId)"
            var list = recentDomFires[k] ?? []
            list.append(now())
            recentDomFires[k] = list
            cleanupIfNeeded()
        }
    }

    /// True (and consumes) when a DOM fire exists inside the window for the
    /// same (name, productId).
    func wasRecentlyFiredViaDom(name: String, productId: String) -> Bool {
        queue.sync {
            let k = "\(name):\(productId)"
            guard var list = recentDomFires[k] else { return false }
            let t = now()
            guard let idx = list.firstIndex(where: { t - $0 < Self.domWindowMs }) else {
                recentDomFires.removeValue(forKey: k)
                return false
            }
            list.removeSubrange(0...idx)
            recentDomFires[k] = list.isEmpty ? nil : list
            return true
        }
    }

    // MARK: - 2) Widget-originated actions (3s, consumable)

    private var pendingWidgetActions: [String: [TimeInterval]] = [:]

    func markWidgetAction(name: String) {
        queue.sync {
            var list = pendingWidgetActions[name] ?? []
            list.append(now())
            pendingWidgetActions[name] = list
            cleanupIfNeeded()
        }
    }

    /// Wildcard marker for direction-ambiguous cart mutations (`updateQuantity`).
    func markWidgetCartMutation() {
        markWidgetAction(name: Self.widgetCartAny)
    }

    /// Called on widget-mirror emit — if the same action's host
    /// dispatcher/Firebase reflection arrives inside the window it gets
    /// swallowed by `consumeWidgetAction`. Product ids in the payload are also
    /// stamped onto the product-scoped DOM window so a touch-fallback fire
    /// for the same product is deduped too.
    func markWidgetItemsFired(name: String, properties: [String: Any]) {
        markWidgetAction(name: name)
        for productId in Self.productIds(in: properties) {
            markDomFire(name: name, productId: productId)
        }
    }

    static func productIds(in properties: [String: Any]) -> [String] {
        var ids: [String] = []
        if let items = properties["items"] as? [[String: Any]] {
            for item in items.prefix(20) {
                for key in ["item_id", "product_id", "product_main_id", "sku"] {
                    if let pid = item[key] as? String, !pid.isEmpty { ids.append(pid) }
                }
            }
        }
        for key in ["item_id", "product_id", "product_main_id", "sku"] {
            if let pid = properties[key] as? String, !pid.isEmpty { ids.append(pid) }
        }
        return ids
    }

    /// True (and consumes) when a marked widget action is inside the window.
    func consumeWidgetAction(name: String) -> Bool {
        queue.sync {
            let t = now()
            let keys = (name == "add_to_cart" || name == "remove_from_cart")
                ? [name, Self.widgetCartAny]
                : [name]
            for k in keys {
                guard var list = pendingWidgetActions[k] else { continue }
                if let idx = list.firstIndex(where: { t - $0 < Self.widgetActionWindowMs }) {
                    list.removeSubrange(0...idx)
                    pendingWidgetActions[k] = list.isEmpty ? nil : list
                    return true
                }
                pendingWidgetActions.removeValue(forKey: k)
            }
            return false
        }
    }

    // MARK: - 3) Search submit (10s window)

    private var lastSearch: (t: TimeInterval, len: Int)?

    func markSearchSubmit(queryLength: Int) {
        queue.sync { lastSearch = (now(), queryLength) }
    }

    /// True when a same-length search was emitted within `searchWindowMs`.
    func wasRecentSearchSubmit(queryLength: Int?) -> Bool {
        queue.sync {
            guard let last = lastSearch,
                  let len = queryLength, len == last.len,
                  now() - last.t < Self.searchWindowMs
            else { return false }
            return true
        }
    }

    // MARK: - 4) Checkout (2s + visit-scoped)

    private var checkoutEmittedThisVisit = false
    private var lastCheckoutEmittedAt: TimeInterval = 0

    func markCheckoutEmitted() {
        queue.sync {
            checkoutEmittedThisVisit = true
            lastCheckoutEmittedAt = now()
        }
    }

    /// Atomic check-and-mark of the checkout visit flag — concurrent ingest
    /// calls on separate host threads must not both pass a split check/mark.
    func consumeCheckoutEmission() -> Bool {
        queue.sync {
            if checkoutEmittedThisVisit ||
                (lastCheckoutEmittedAt > 0 && now() - lastCheckoutEmittedAt < Self.checkoutWindowMs) {
                return true
            }
            checkoutEmittedThisVisit = true
            lastCheckoutEmittedAt = now()
            return false
        }
    }

    func wasCheckoutEmittedThisVisit() -> Bool {
        queue.sync {
            checkoutEmittedThisVisit ||
                (lastCheckoutEmittedAt > 0 && now() - lastCheckoutEmittedAt < Self.checkoutWindowMs)
        }
    }

    func clearCheckoutDedup() {
        queue.sync {
            checkoutEmittedThisVisit = false
            lastCheckoutEmittedAt = 0
        }
    }

    // MARK: - 5) Purchase (visit-scoped emit flags + 30-day transaction_id)

    private var dlPurchaseEmittedThisVisit = false
    private var domPurchaseEmittedThisVisit = false

    func markPurchaseEmitted() {
        queue.sync { dlPurchaseEmittedThisVisit = true }
    }

    /// Atomic check-and-mark of the purchase visit flag.
    func consumePurchaseEmission() -> Bool {
        queue.sync {
            if dlPurchaseEmittedThisVisit || domPurchaseEmittedThisVisit { return true }
            dlPurchaseEmittedThisVisit = true
            return false
        }
    }

    func markDomPurchaseEmitted() {
        queue.sync { domPurchaseEmittedThisVisit = true }
    }

    func wasPurchaseEmittedThisVisit() -> Bool {
        queue.sync { dlPurchaseEmittedThisVisit || domPurchaseEmittedThisVisit }
    }

    func wasDomPurchaseEmittedThisVisit() -> Bool {
        queue.sync { domPurchaseEmittedThisVisit }
    }

    /// Reset on every screen (visit) change and on teardown/revoke — the 2s
    /// checkout safety window must not carry into a new screen, and a second
    /// order on a later screen must be allowed.
    func resetVisitScopedFlags() {
        queue.sync {
            dlPurchaseEmittedThisVisit = false
            domPurchaseEmittedThisVisit = false
            checkoutEmittedThisVisit = false
            lastCheckoutEmittedAt = 0
        }
    }

    // MARK: - 6) Host-channel echoes (dispatcher ↔ Firebase hook, 3s)

    private var hostFires: [String: (source: String, at: TimeInterval)] = [:]

    /// Same action arriving via a SECOND host channel (e.g. dispatcher AND
    /// the Firebase hook's GA4 reflection) inside the window — the echo is
    /// consumed. Same-source repeats are not suppressed: a user can tap
    /// "add to cart" twice through one channel.
    func consumeHostEcho(name: String, productId: String, source: String) -> Bool {
        queue.sync {
            let k = "\(name):\(productId)"
            let t = now()
            guard let prev = hostFires[k], t - prev.at < Self.domWindowMs else {
                hostFires[k] = (source, t)
                return false
            }
            if prev.source == source {
                hostFires[k] = (source, t)
                return false
            }
            // Cross-source echo — consume but KEEP the marker anchored at the
            // first sighting so further echoes of the same action (dispatcher
            // + Firebase can each forward once) are swallowed in the window.
            return true
        }
    }

    // MARK: - 7) Native-fallback → late host reflection (3s)

    private var nativeFallbackFires: [String: [TimeInterval]] = [:]

    /// Called after a touch-fallback emit — a host/Firebase reflection of
    /// the same action arriving late (past the widget-mark window) is
    /// consumed instead of double-emitting.
    func markNativeFallback(name: String, productId: String) {
        queue.sync {
            let k = "\(name):\(productId)"
            var list = nativeFallbackFires[k] ?? []
            list.append(now())
            nativeFallbackFires[k] = list
        }
    }

    func consumeNativeFallback(name: String, productId: String) -> Bool {
        queue.sync {
            let k = "\(name):\(productId)"
            let t = now()
            for key in [k, "\(name):"] {
                guard var list = nativeFallbackFires[key] else { continue }
                if let idx = list.firstIndex(where: { t - $0 < Self.domWindowMs }) {
                    list.removeSubrange(0...idx)
                    nativeFallbackFires[key] = list.isEmpty ? nil : list
                    return true
                }
                nativeFallbackFires.removeValue(forKey: key)
            }
            return false
        }
    }

    // MARK: - Full reset

    func reset() {
        queue.sync {
            recentDomFires.removeAll()
            pendingWidgetActions.removeAll()
            hostFires.removeAll()
            nativeFallbackFires.removeAll()
            lastSearch = nil
            checkoutEmittedThisVisit = false
            lastCheckoutEmittedAt = 0
            dlPurchaseEmittedThisVisit = false
            domPurchaseEmittedThisVisit = false
        }
    }

    /// Triggered on the total marker count across both maps (not the
    /// distinct-key count) and prunes each surviving list down to its
    /// still-live timestamps — a handful of keys with long-unconsumed
    /// widget/DOM marks would otherwise never shrink.
    private func cleanupIfNeeded() {
        let totalMarkers = recentDomFires.values.reduce(0) { $0 + $1.count }
            + pendingWidgetActions.values.reduce(0) { $0 + $1.count }
            + nativeFallbackFires.values.reduce(0) { $0 + $1.count }
            + hostFires.count
        guard totalMarkers > Self.cleanupThreshold else { return }
        let t = now()
        let domHorizon = t - Self.domWindowMs
        let widgetHorizon = t - Self.widgetActionWindowMs
        recentDomFires = recentDomFires.compactMapValues { ts -> [TimeInterval]? in
            let kept = ts.filter { $0 >= domHorizon }
            return kept.isEmpty ? nil : kept
        }
        pendingWidgetActions = pendingWidgetActions.compactMapValues { ts -> [TimeInterval]? in
            let kept = ts.filter { $0 >= widgetHorizon }
            return kept.isEmpty ? nil : kept
        }
        nativeFallbackFires = nativeFallbackFires.compactMapValues { ts -> [TimeInterval]? in
            let kept = ts.filter { $0 >= domHorizon }
            return kept.isEmpty ? nil : kept
        }
        hostFires = hostFires.filter { $0.value.at >= domHorizon }
    }
}
