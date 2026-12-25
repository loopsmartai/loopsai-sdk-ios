import Foundation
import ObjectiveC

/// Native `window.dataLayer` counterpart — port of web `collectors/datalayer.ts`.
///
/// Three feed channels:
/// 1. `LoopsAnalyticsDispatcher` — the host app's canonical events
///    (`DataLayerCollector.shared.ingest(name:payload:)`). Widget-originated
///    `trackEvent` reflections do NOT reach this channel — the chat engine
///    routes those only to sink/customer adapters, so widget actions are
///    never double-counted as host events.
/// 2. GA4-shaped raw payloads via `ingestDataLayer(_:)`.
/// 3. A `FIRAnalytics` runtime hook (when present; opt-out via
///    `autoHookFirebase`) — GA4 e-commerce events.
///
/// Every flow passes the 3s widget dedup, 10s search dedup, and 30-day
/// transaction dedup layers.
public final class DataLayerCollector: @unchecked Sendable {
    public static let shared = DataLayerCollector()

    /// Set once by the chat SDK (`LoopsAnalyticsConfig` option); `false`
    /// disables the Firebase swizzle. Opt-in — off until the host options or
    /// the remote `zestConfig` enable it.
    public var autoHookFirebase = false

    private init() {}

    // MARK: - Channel 1: canonical/dispatcher event

    /// Called by `LoopsAnalyticsDispatcher.dispatch(_:)` fan-out for
    /// host-originated events. `payload` is the canonical envelope (`event`,
    /// `ecommerce.items`, `value`, `currency`, `transaction_id`,
    /// `search_term`, `item_list_id`, …).
    public static let normalizedEventNames: Set<String> = [
        "view_item", "view_item_list", "select_item", "listing_item_click",
        "add_to_cart", "remove_from_cart", "add_to_wishlist", "remove_from_wishlist",
        "begin_checkout", "purchase", "purchase_completed",
        "search", "view_search_results", "search_clicked", "search_submit", "search_results_update",
        "variant_change", "filter_apply", "filter_remove", "sort_change",
        "link_click", "product_questions_shown",
    ]

    /// Feed channel of the event — dispatcher fan-out vs GA4 dataLayer vs
    /// the Firebase hook. The same user action can arrive on two channels;
    /// `Dedup.consumeHostEcho` swallows the second copy.
    public enum IngestSource: String {
        case datalayer, dispatcher, firebase
    }

    public func ingest(
        name: String,
        payload: [String: Any],
        path explicitPath: String? = nil,
        source: IngestSource = .datalayer
    ) {
        ingest(name: name, payload: payload, path: explicitPath, source: source, targetCore: nil)
    }

    func ingest(
        name: String,
        payload: [String: Any],
        path explicitPath: String? = nil,
        source: IngestSource = .datalayer,
        targetCore: LoopsAIAnalytics.Core?
    ) {
        guard let core = targetCore ?? LoopsAIAnalytics.coreForLiveIngest(
            name: name, payload: payload, path: explicitPath
        ) else { return }
        guard core.isStarted else {
            if core.emitter.pendingRemoteDecision, !core.consent.isRevoked {
                LoopsAIAnalytics.bufferPreCoreIngest(name: name, payload: payload, path: explicitPath)
            }
            return
        }
        guard !core.consent.isRevoked else { return }
        let dedup = Dedup.shared
        let canonical = canonicalName(name)
        let routePath = explicitPath ?? core.emitter.routeAttributionPath ?? "/"
        let pidKey = firstProductId(from: payload) ?? ""

        var mappedByRules: String?
        var payload = payload
        if let rules = core.remoteRules {
            let engine = RulesEngine(rules: rules)
            // Canonicalize the mapped name only when it resolves to a known
            // funnel event — a rule targeting a custom `loops_ai_*` event
            // must keep its prefix or reports keyed to the configured name
            // miss those events.
            if let mapped = engine.matchDataLayerEvent(name: name) {
                let c = canonicalName(mapped)
                mappedByRules = Self.normalizedEventNames.contains(c) ? c : mapped
            }
            payload = engine.enrichPayload(
                payload, path: routePath,
                deepLinkURL: SessionAttribution.shared.lastDeepLinkURL.flatMap { URL(string: $0) })
        }
        // A rules-mapped name that resolves to a known funnel event (e.g. a
        // merchant's `custom_add` → `add_to_cart`) must still get cart
        // memory, dedup and ecommerce.items parsing — not the raw default
        // passthrough.
        let dispatchName = mappedByRules.flatMap { Self.normalizedEventNames.contains($0) ? $0 : nil } ?? canonical

        switch dispatchName {
        case "view_item":
            guard let item = detailItem(from: payload) else { return }
            guard !dedup.consumeHostEcho(name: dispatchName, productId: pidKey, source: source.rawValue) else { return }
            ProductCatalog.shared.remember(properties: item.wireObject())
            let ctx = AnalyticsScreenContext.detail(item: item)
            core.emitter.updateScreenContext(ctx)
            core.emitter.screen(screenName(of: routePath), path: routePath, context: ctx)

        case "view_item_list", "listing_item_click":
            // The widget's own list ("loopsai") is not a host catalog screen.
            let listId = (payload["item_list_id"] as? String)
                ?? ((payload["ecommerce"] as? [String: Any])?["item_list_id"] as? String)
            if listId == "loopsai" { return }
            let items = listItems(from: payload)
            ProductCatalog.shared.remember(properties: ["items": items.map { $0.wireObject() }])
            if dispatchName == "listing_item_click" {
                guard !dedup.consumeWidgetAction(name: dispatchName) else { return }
                var props = commerceProps(from: payload)
                if let pos = payload["position"] as? Int ?? payload["index"] as? Int { props["position"] = pos }
                if let sid = Sanitizer.safeCode(payload["search_id"] as? String, max: 80) { props["search_id"] = sid }
                emitOnce(core, name: dispatchName, path: routePath, props: props, productId: pidKey, source: source)
                return
            }
            guard !dedup.consumeHostEcho(name: dispatchName, productId: pidKey, source: source.rawValue) else { return }
            let term = searchTerm(from: payload)
            let ctx: AnalyticsScreenContext = term != nil
                ? .search(queryLength: term?.count, resultCount: items.isEmpty ? nil : items.count, items: items)
                : .listing(items: items)
            core.emitter.updateScreenContext(ctx)
            core.emitter.screen(screenName(of: routePath), path: routePath, context: ctx)

        case "add_to_wishlist", "remove_from_wishlist",
             "variant_change", "filter_apply", "filter_remove", "sort_change",
             "product_questions_shown":
            guard !dedup.consumeWidgetAction(name: dispatchName) else { return }
            if dispatchName == "add_to_wishlist" || dispatchName == "remove_from_wishlist" {
                dedup.markDomFire(name: dispatchName, productId: firstProductId(from: payload) ?? "")
            }
            var props = commerceProps(from: payload)
            for key in ["item_variant", "variant", "filter_name", "filter_value", "sort_by", "question_source"] {
                if props[key] == nil, let v = payload[key] as? String,
                   let safe = Sanitizer.safeCode(v, max: 120) {
                    props[key] = safe
                }
            }
            emitOnce(core, name: dispatchName, path: routePath, props: props, productId: pidKey, source: source)

        case "search_submit":
            let term = searchTerm(from: payload)
            let qlen = term?.count ?? (payload["query_length"] as? Int)
            guard !dedup.wasRecentSearchSubmit(queryLength: qlen) else { return }
            var props: [String: Any] = [:]
            if let qlen { props["query_length"] = qlen }
            if let n = payload["result_count"] as? Int ?? (payload["item_count"] as? Int) {
                props["result_count"] = n
                if n == 0 { props["zero_results"] = true }
            }
            if let sid = Sanitizer.safeCode(payload["search_id"] as? String, max: 80) { props["search_id"] = sid }
            if let ms = payload["response_ms"] as? Int, ms >= 0 { props["response_ms"] = ms }
            if let ms = payload["api_ms"] as? Int, ms >= 0 { props["api_ms"] = ms }
            if core.effectiveCaptureQuery, let q = Sanitizer.safeCode(term, max: 100) {
                props["query"] = q
            }
            if let qlen { dedup.markSearchSubmit(queryLength: qlen) }
            emitOnce(core, name: "search_submit", path: routePath, props: props, productId: pidKey, source: source)

        case "search_results_update":
            var props: [String: Any] = [:]
            if let sid = Sanitizer.safeCode(payload["search_id"] as? String, max: 80) { props["search_id"] = sid }
            if let trig = Sanitizer.safeCode(payload["trigger"] as? String, max: 40) { props["trigger"] = trig }
            if let n = payload["result_count"] as? Int ?? (payload["item_count"] as? Int) {
                props["result_count"] = n
                if n == 0 { props["zero_results"] = true }
            }
            if let ms = payload["response_ms"] as? Int, ms >= 0 { props["response_ms"] = ms }
            if let ms = payload["api_ms"] as? Int, ms >= 0 { props["api_ms"] = ms }
            let items = listItems(from: payload)
            if !items.isEmpty {
                props["items"] = items.map { $0.wireObject() }
                ProductCatalog.shared.remember(properties: ["items": props["items"] as Any])
            }
            emitOnce(core, name: "search_results_update", path: routePath, props: props, productId: pidKey, source: source)

        case "link_click":
            guard let linkProps = Self.classifyLinkPayload(payload) else { return }
            emitOnce(core, name: "link_click", path: routePath, props: linkProps, productId: pidKey, source: source)

        case "add_to_cart":
            guard !dedup.consumeWidgetAction(name: "add_to_cart") else { return }
            let props = commerceProps(from: payload)
            let lines = lineItems(from: payload)
            if !lines.isEmpty {
                for line in lines {
                    dedup.markDomFire(name: "add_to_cart", productId: line.productId)
                    let wire = line.wireObject()
                    core.store.rememberCartItem(wire)
                    ProductCatalog.shared.remember(properties: wire)
                }
            } else if let item = detailItem(from: payload) {
                dedup.markDomFire(name: "add_to_cart", productId: item.productId)
                var wire = item.wireObject()
                if let qty = payload["quantity"] as? Int, qty > 0 { wire["quantity"] = qty }
                core.store.rememberCartItem(wire)
                ProductCatalog.shared.remember(properties: wire)
            } else if let pid = firstProductId(from: payload) {
                dedup.markDomFire(name: "add_to_cart", productId: pid)
                core.store.rememberCartItem(["product_id": pid])
            }
            emitOnce(core, name: "add_to_cart", path: routePath, props: props, productId: pidKey, source: source)

        case "remove_from_cart":
            guard !dedup.consumeWidgetAction(name: "remove_from_cart") else { return }
            let props = commerceProps(from: payload)
            let lines = lineItems(from: payload)
            if !lines.isEmpty {
                for line in lines {
                    dedup.markDomFire(name: "remove_from_cart", productId: line.productId)
                    core.store.forgetCartItem(line.productId)
                }
            } else if let pid = firstProductId(from: payload) {
                dedup.markDomFire(name: "remove_from_cart", productId: pid)
                core.store.forgetCartItem(pid)
            }
            emitOnce(core, name: "remove_from_cart", path: routePath, props: props, productId: pidKey, source: source)

        case "begin_checkout":
            guard !dedup.consumeWidgetAction(name: "begin_checkout"),
                  !dedup.consumeCheckoutEmission() else { return }
            emitOnce(core, name: "begin_checkout", path: routePath,
                     props: commerceProps(from: payload), productId: pidKey, source: source)

        case "purchase_completed":
            guard !dedup.consumeWidgetAction(name: "purchase_completed") else { return }
            var props = commerceProps(from: payload)
            // A transaction_id-like field that failed validation (e.g.
            // email-shaped) must not silently become an anonymous purchase
            // that then suppresses a later, valid purchase this visit. GA4
            // payloads can carry it nested under `ecommerce` too.
            let ecom = payload["ecommerce"] as? [String: Any]
            let rawTxPresent = (payload["transaction_id"] as? String) != nil
                || (payload["order_id"] as? String) != nil
                || (ecom?["transaction_id"] as? String) != nil
                || (ecom?["order_id"] as? String) != nil
            if rawTxPresent && props["transaction_id"] == nil { return }
            // Validate before consuming the once-flag: an invalid
            // transaction id must not suppress a later valid purchase.
            guard !dedup.consumePurchaseEmission() else { return }
            props["client_observed"] = true
            emitOnce(core, name: "purchase_completed", path: routePath, props: props, productId: pidKey, source: source)

        default:
            guard let mapped = mappedByRules else { return }
            emitOnce(core, name: mapped, path: routePath,
                     props: Sanitizer.sanitizeProperties(payload), productId: pidKey, source: source)
        }
    }

    /// Emit point shared by all ingest cases — swallows a late host/Firebase
    /// reflection of a touch fallback (`consumeNativeFallback`) and a
    /// second-channel copy of the same host action (`consumeHostEcho`).
    private func emitOnce(
        _ core: LoopsAIAnalytics.Core,
        name: String,
        path: String,
        props: [String: Any],
        productId: String,
        source: IngestSource
    ) {
        let dedup = Dedup.shared
        if dedup.consumeNativeFallback(name: name, productId: productId) { return }
        if dedup.consumeHostEcho(name: name, productId: productId, source: source.rawValue) { return }
        core.emitter.track(name, path: path, properties: props, sanitize: false)
    }

    /// Channel 2: GA4-shaped raw payload — same gate as `ingest(name:payload:)`.
    public func ingestDataLayer(_ event: [String: Any]) {
        guard let name = event["event"] as? String ?? event["name"] as? String else { return }
        ingest(name: name, payload: event)
    }

    // MARK: - Channel 3: FIRAnalytics runtime observer (best-effort)

    private static var firebaseHookInstalled = false
    private static var originalLogImp: IMP?

    /// Observes `+[FIRAnalytics logEventWithName:parameters:]` when Firebase is
    /// linked; the original IMP is always invoked. Swizzled once per process.
    public func installFirebaseHookIfPresent() {
        guard autoHookFirebase, !Self.firebaseHookInstalled,
              let cls = NSClassFromString("FIRAnalytics")
        else { return }

        let sel = NSSelectorFromString("logEventWithName:parameters:")
        guard let method = class_getClassMethod(cls, sel) else { return }
        Self.firebaseHookInstalled = true
        Self.originalLogImp = method_getImplementation(method)

        typealias LogFn = @convention(c) (AnyClass, Selector, NSString, NSDictionary?) -> Void
        let block: @convention(block) (AnyClass, NSString, NSDictionary?) -> Void = {
            (target, name, params) in
            if let orig = Self.originalLogImp {
                unsafeBitCast(orig, to: LogFn.self)(target, sel, name, params)
            }
            DataLayerCollector.shared.ingestFirebase(name: name as String, parameters: params as? [String: Any] ?? [:])
        }
        method_setImplementation(method, imp_implementationWithBlock(block))
    }

    /// GA4 e-commerce mapping — standard `item_id`/`item_name`/`price` fields.
    private func ingestFirebase(name: String, parameters: [String: Any]) {
        guard autoHookFirebase, Self.ga4Events.contains(name) else { return }
        ingest(name: name, payload: parameters, source: .firebase)
    }

    private static let ga4Events: Set<String> = [
        "view_item", "view_item_list", "add_to_cart", "remove_from_cart",
        "add_to_wishlist", "begin_checkout", "purchase", "search", "view_search_results",
        "select_item",
    ]

    // MARK: - Mapping helpers

    /// Reduces a GA4/host name to the Loops AI Analytics canonical name
    /// (`loops_ai_*` prefix strip + `purchase` normalize +
    /// `search`/`view_search_results`/`select_item` normalization).
    private func canonicalName(_ name: String) -> String {
        var n = name
        if n.hasPrefix("loops_ai_") { n = String(n.dropFirst("loops_ai_".count)) }
        switch n {
        case "purchase": return "purchase_completed"
        case "search", "view_search_results", "search_clicked": return "search_submit"
        case "select_item": return "listing_item_click"
        default: return n
        }
    }

    private func searchTerm(from payload: [String: Any]) -> String? {
        (payload["search_term"] as? String)
            ?? (payload["query"] as? String)
            ?? (payload["searchQuery"] as? String)
    }

    private func firstItemDict(from payload: [String: Any]) -> [String: Any]? {
        if let item = payload["item"] as? [String: Any] { return item }
        if let items = payload["items"] as? [[String: Any]] { return items.first }
        if let ecommerce = payload["ecommerce"] as? [String: Any],
           let items = ecommerce["items"] as? [[String: Any]] { return items.first }
        return nil
    }

    private func firstProductId(from payload: [String: Any]) -> String? {
        let dict = firstItemDict(from: payload) ?? payload
        return ProductCatalog.productId(in: dict)
    }

    private func detailItem(from payload: [String: Any]) -> AnalyticsDetailItem? {
        let dict = firstItemDict(from: payload) ?? payload
        guard let pid = firstProductId(from: payload) else { return nil }
        var item = AnalyticsDetailItem(productId: pid)
        item.itemId = dict["item_id"] as? String
        item.productMainId = dict["product_main_id"] as? String
        item.sku = dict["sku"] as? String
        item.name = Sanitizer.boundedString(
            (dict["item_name"] as? String) ?? (dict["name"] as? String), max: 200)
        item.category = Sanitizer.boundedString(
            (dict["item_category"] as? String) ?? (dict["category"] as? String), max: 80)
        item.brand = Sanitizer.boundedString(dict["item_brand"] as? String ?? (dict["brand"] as? String), max: 80)
        item.variant = Sanitizer.boundedString(dict["item_variant"] as? String ?? (dict["variant"] as? String), max: 80)
        item.price = Sanitizer.parseNumber(dict["price"])
        item.currency = Sanitizer.normalizeCurrency(
            dict["currency"] as? String ?? (payload["currency"] as? String))
        return item
    }

    private func listItems(from payload: [String: Any]) -> [AnalyticsListItem] {
        var rawItems = payload["items"] as? [[String: Any]]
        if rawItems == nil, let ecommerce = payload["ecommerce"] as? [String: Any] {
            rawItems = ecommerce["items"] as? [[String: Any]]
        }
        return (rawItems ?? []).prefix(20).compactMap { dict -> AnalyticsListItem? in
            guard let pid = ProductCatalog.productId(in: dict) else { return nil }
            var item = AnalyticsListItem(productId: pid)
            item.position = dict["position"] as? Int ?? dict["index"] as? Int
            item.itemId = dict["item_id"] as? String
            item.productMainId = dict["product_main_id"] as? String
            item.sku = dict["sku"] as? String
            item.name = Sanitizer.boundedString(
                (dict["item_name"] as? String) ?? (dict["name"] as? String), max: 200)
            item.category = Sanitizer.boundedString(
                (dict["item_category"] as? String) ?? (dict["category"] as? String), max: 80)
            item.brand = Sanitizer.boundedString(dict["item_brand"] as? String ?? (dict["brand"] as? String), max: 80)
            item.variant = Sanitizer.boundedString(dict["item_variant"] as? String ?? (dict["variant"] as? String), max: 80)
            item.price = Sanitizer.parseNumber(dict["price"])
            item.currency = Sanitizer.normalizeCurrency(dict["currency"] as? String)
            return item
        }
    }

    /// Cart/checkout/purchase lines — same extraction plus `quantity`.
    private func lineItems(from payload: [String: Any]) -> [AnalyticsLineItem] {
        var rawItems = payload["items"] as? [[String: Any]]
        if rawItems == nil, let ecommerce = payload["ecommerce"] as? [String: Any] {
            rawItems = ecommerce["items"] as? [[String: Any]]
        }
        return (rawItems ?? []).prefix(20).compactMap { dict -> AnalyticsLineItem? in
            guard let pid = ProductCatalog.productId(in: dict) else { return nil }
            var item = AnalyticsLineItem(
                productId: pid,
                quantity: (dict["quantity"] as? Int) ?? 1
            )
            item.itemId = dict["item_id"] as? String
            item.productMainId = dict["product_main_id"] as? String
            item.sku = dict["sku"] as? String
            item.name = Sanitizer.boundedString(
                (dict["item_name"] as? String) ?? (dict["name"] as? String), max: 200)
            item.category = Sanitizer.boundedString(
                (dict["item_category"] as? String) ?? (dict["category"] as? String), max: 80)
            item.brand = Sanitizer.boundedString(dict["item_brand"] as? String ?? (dict["brand"] as? String), max: 80)
            item.variant = Sanitizer.boundedString(dict["item_variant"] as? String ?? (dict["variant"] as? String), max: 80)
            item.price = Sanitizer.parseNumber(dict["price"])
            item.currency = Sanitizer.normalizeCurrency(dict["currency"] as? String)
            return item
        }
    }

    /// Commerce props — multi-item payloads keep `quantity`/`price`/`currency`
    /// per line via `AnalyticsLineItem` (the stale draft dropped these).
    private func commerceProps(from payload: [String: Any]) -> [String: Any] {
        var props: [String: Any] = [:]
        let ecom = payload["ecommerce"] as? [String: Any]
        if let raw = (payload["transaction_id"] as? String)
            ?? (payload["order_id"] as? String)
            ?? (ecom?["transaction_id"] as? String)
            ?? (ecom?["order_id"] as? String),
           let tx = Sanitizer.normalizeTransactionId(raw) {
            props["transaction_id"] = tx
        }
        if let v = Sanitizer.parseNumber(
            payload["value"] ?? payload["revenue"] ?? payload["total"]
                ?? ecom?["value"] ?? ecom?["revenue"] ?? ecom?["total"]
        ) {
            props["value"] = v
        }
        if let c = Sanitizer.normalizeCurrency(
            (payload["currency"] as? String) ?? (ecom?["currency"] as? String)
        ) {
            props["currency"] = c
        }
        let items = lineItems(from: payload)
        if !items.isEmpty {
            props["items"] = items.map { $0.wireObject() }
            if items.count == 1, props["transaction_id"] == nil,
               let pid = items[0].safeProductId {
                props["product_id"] = pid
            }
            let rawCount = (payload["items"] as? [[String: Any]])?.count
                ?? (ecom?["items"] as? [[String: Any]])?.count
                ?? 0
            let truncated = rawCount > 20 || (payload["items_truncated"] as? Bool) == true
            if truncated {
                props["items_truncated"] = true
            } else if props["value"] == nil, items.allSatisfy({ ($0.price ?? -1) >= 0 }) {
                let sum = items.reduce(0.0) { $0 + ($1.price ?? 0) * Double(max($1.quantity ?? 1, 1)) }
                props["value"] = (sum * 100).rounded() / 100
            }
        } else if let item = detailItem(from: payload) {
            var wire = item.wireObject()
            let qty = (payload["quantity"] as? Int).flatMap { $0 > 0 ? $0 : nil }
            if let qty { wire["quantity"] = qty }
            props["items"] = [wire]
            if props["transaction_id"] == nil, let pid = item.safeProductId {
                props["product_id"] = pid
            }
            if props["value"] == nil, let price = item.price, price >= 0 {
                let total = price * Double(qty ?? 1)
                props["value"] = (total * 100).rounded() / 100
            }
        }
        return props
    }

    static func classifyLinkPayload(_ payload: [String: Any]) -> [String: Any]? {
        if (payload["link_type"] as? String) == "contact" {
            return ["link_type": "contact"]
        }
        let raw = (payload["link_target"] as? String)
            ?? (payload["href"] as? String)
            ?? (payload["url"] as? String)
        guard let raw, !raw.isEmpty else { return nil }
        return classifyLinkURLString(raw)
    }

    static func classifyLinkURLString(_ raw: String) -> [String: Any]? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = trimmed.lowercased()
        if lower.hasPrefix("mailto:") || lower.hasPrefix("tel:") {
            return ["link_type": "contact"]
        }
        let candidate = trimmed.contains("://") ? trimmed : "https://\(trimmed)"
        guard let url = URL(string: candidate),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = url.host,
              let safeHost = Sanitizer.safeCode(host, max: 80)
        else { return nil }
        return ["link_type": "external", "link_target": safeHost]
    }

    private func screenName(of path: String) -> String {
        path.split(separator: "/").last.map(String.init) ?? "root"
    }
}
