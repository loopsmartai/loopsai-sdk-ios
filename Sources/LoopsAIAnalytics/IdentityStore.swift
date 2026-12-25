import Foundation

/// Loops AI Analytics identity persistence — the native analogue of web
/// `identity/identity.ts`.
///
/// `site_visitor_id`: pseudonymous UUID persisted in `UserDefaults` under
/// `com.loopsai.analytics.*` keys. Survives app relaunches, is cleared on
/// uninstall (no Keychain — same reasoning as `LoopsSessionStore`: an
/// anonymous id must not outlive the install).
///
/// `site_session_id`: `{id, last_activity_at}` persisted in the same store —
/// the app analogue of web sessionStorage. Process death inside the idle
/// window resumes the session rather than starting a new one mid-funnel.
final class IdentityStore: @unchecked Sendable {
    struct StoredSession: Equatable {
        var id: String
        var lastActivityAt: TimeInterval   // epoch seconds
        var visitorId: String?
    }

    private static let visitorKey = "com.loopsai.analytics.visitorId"
    private static let sessionKey = "com.loopsai.analytics.session"
    private static let seenTxBase = "com.loopsai.analytics.seenTransactions"
    private static let cartBase = "com.loopsai.analytics.cart"
    private static let domPurchaseBase = "com.loopsai.analytics.domPurchase"
    private static let txTTL: TimeInterval = 30 * 24 * 60 * 60
    private static let txMax = 50
    private static let cartMax = 20
    private static let domPurchaseTTL: TimeInterval = 30 * 60

    private let defaults: UserDefaults
    private let agentScope: String?
    private let queue = DispatchQueue(label: "com.loopsai.analytics.identity.store")

    private var seenTxKey: String { scoped(Self.seenTxBase) }
    private var cartKey: String { scoped(Self.cartBase) }
    private var domPurchaseKey: String { scoped(Self.domPurchaseBase) }

    private func scoped(_ base: String) -> String {
        guard let agentScope, !agentScope.isEmpty else { return base }
        return "\(base).\(agentScope)"
    }

    init(defaults: UserDefaults = .standard, agentScope: String? = nil) {
        self.defaults = defaults
        self.agentScope = agentScope
    }

    /// Every commerce key across all agent namespaces — consent revocation
    /// wipes globally, not just the active agent's slice.
    private func allCommerceKeys() -> [String] {
        let bases = [Self.seenTxBase, Self.cartBase, Self.domPurchaseBase]
        return defaults.dictionaryRepresentation().keys.filter { key in
            bases.contains { key == $0 || key.hasPrefix($0 + ".") }
        }
    }

    // MARK: - Visitor id

    /// Returns the persisted visitor id, minting + storing a new one on first
    /// use. Self-heal: if `visitorId` was deleted but a live (not yet idle)
    /// StoredSession still holds a valid UUID, it is written back — the
    /// visitor↔session 1:1 correlation is preserved.
    func visitorId() -> String {
        queue.sync { visitorIdUnlocked(now: Date().timeIntervalSince1970) }
    }

    func peekVisitorId() -> String? {
        queue.sync {
            guard let existing = defaults.string(forKey: Self.visitorKey),
                  Sanitizer.isUuid(existing)
            else { return nil }
            return existing
        }
    }

    /// Self-healing variant that honors `idleTimeout` — SessionManager calls
    /// it from inside its queue (no re-entrancy).
    func visitorId(now: TimeInterval, idleTimeout: TimeInterval) -> String {
        queue.sync {
            if let existing = defaults.string(forKey: Self.visitorKey), Sanitizer.isUuid(existing) {
                return existing
            }
            if let stored = sessionUnlocked(),
               now - stored.lastActivityAt <= idleTimeout,
               let vid = stored.visitorId, Sanitizer.isUuid(vid) {
                defaults.set(vid, forKey: Self.visitorKey)
                return vid
            }
            let id = UUID().uuidString.lowercased()
            defaults.set(id, forKey: Self.visitorKey)
            return id
        }
    }

    private func visitorIdUnlocked(now: TimeInterval) -> String {
        if let existing = defaults.string(forKey: Self.visitorKey), Sanitizer.isUuid(existing) {
            return existing
        }
        if let stored = sessionUnlocked(),
           let vid = stored.visitorId, Sanitizer.isUuid(vid) {
            defaults.set(vid, forKey: Self.visitorKey)
            return vid
        }
        let id = UUID().uuidString.lowercased()
        defaults.set(id, forKey: Self.visitorKey)
        return id
    }

    // MARK: - Session

    private func sessionUnlocked() -> StoredSession? {
        guard let dict = defaults.dictionary(forKey: Self.sessionKey),
              let id = dict["id"] as? String, Sanitizer.isUuid(id),
              let last = dict["last_activity_at"] as? TimeInterval
        else { return nil }
        let visitor = dict["visitor_id"] as? String
        return StoredSession(id: id, lastActivityAt: last, visitorId: visitor)
    }

    func session() -> StoredSession? {
        queue.sync { sessionUnlocked() }
    }

    func writeSession(_ session: StoredSession) {
        queue.sync {
            var dict: [String: Any] = [
                "id": session.id,
                "last_activity_at": session.lastActivityAt,
            ]
            if let visitorId = session.visitorId { dict["visitor_id"] = visitorId }
            defaults.set(dict, forKey: Self.sessionKey)
        }
    }

    // MARK: - Cart memory (max 20 items — checkout attribution)

    private func cartUnlocked() -> [String: [String: Any]] {
        (defaults.dictionary(forKey: cartKey) as? [String: [String: Any]]) ?? [:]
    }

    func rememberCartItem(_ item: [String: Any]) {
        queue.sync {
            guard let pid = item["product_id"] as? String, !pid.isEmpty else { return }
            var cart = cartUnlocked()
            cart[pid] = item
            if cart.count > Self.cartMax {
                // Deterministic trim: first N by sorted product_id.
                for key in cart.keys.sorted().dropFirst(Self.cartMax) {
                    cart.removeValue(forKey: key)
                }
            }
            defaults.set(cart, forKey: cartKey)
        }
    }

    func forgetCartItem(_ productId: String) {
        queue.sync {
            var cart = cartUnlocked()
            cart.removeValue(forKey: productId)
            defaults.set(cart, forKey: cartKey)
        }
    }

    func rememberCartItems(_ items: [[String: Any]]) {
        for item in items { rememberCartItem(item) }
    }

    func rememberedCartItems() -> [[String: Any]] {
        queue.sync {
            cartUnlocked().keys.sorted().compactMap { cartUnlocked()[$0] }
        }
    }

    /// Post-purchase wipe — a submitted order must not leak its cart into the
    /// next order's `items_inferred` fallback.
    func clearRememberedCartItems() {
        queue.sync { defaults.removeObject(forKey: cartKey) }
    }

    // MARK: - DOM purchase memory (30-min TTL — touch-fallback double count)

    func markDomPurchase(path: String, orderNo: String?, now: TimeInterval) {
        queue.sync {
            var dict: [String: Any] = ["path": path, "at": now]
            if let orderNo { dict["order_no"] = orderNo }
            defaults.set(dict, forKey: domPurchaseKey)
        }
    }

    /// True when a DOM-fallback purchase was emitted for the same path within
    /// the last 30 minutes. A different order number on the same confirmation
    /// path is a *repeat* order, not a duplicate of the fallback.
    func wasRecentDomPurchase(path: String, orderNo: String?, now: TimeInterval) -> Bool {
        queue.sync {
            guard let dict = defaults.dictionary(forKey: domPurchaseKey),
                  let p = dict["path"] as? String,
                  let at = dict["at"] as? TimeInterval,
                  p == path, now - at < Self.domPurchaseTTL
            else { return false }
            guard let orderNo, let stored = dict["order_no"] as? String else { return true }
            return stored == orderNo
        }
    }

    // MARK: - Purchase transaction dedup (30-day TTL, ≤50 ids — web parity)

    /// `true` if this transaction id was already seen (and the event must be
    /// dropped); otherwise records it and returns `false`. Only the id and a
    /// timestamp are stored — no PII.
    func markTransactionSeen(_ transactionId: String, now: TimeInterval) -> Bool {
        queue.sync { () -> Bool in
            var seen = (defaults.dictionary(forKey: seenTxKey) as? [String: TimeInterval]) ?? [:]
            seen = seen.filter { now - $0.value < Self.txTTL }
            if seen[transactionId] != nil { return true }
            seen[transactionId] = now
            let top = Array(seen.sorted { $0.value > $1.value }.prefix(Self.txMax))
            let trimmed = Dictionary(uniqueKeysWithValues: top)
            defaults.set(trimmed, forKey: seenTxKey)
            return false
        }
    }

    // MARK: - Wipe (consent revoke)

    func clearCommerceState() {
        queue.sync {
            for key in allCommerceKeys() { defaults.removeObject(forKey: key) }
        }
    }

    func clearAll() {
        queue.sync {
            defaults.removeObject(forKey: Self.visitorKey)
            defaults.removeObject(forKey: Self.sessionKey)
            for key in allCommerceKeys() { defaults.removeObject(forKey: key) }
        }
    }
}
