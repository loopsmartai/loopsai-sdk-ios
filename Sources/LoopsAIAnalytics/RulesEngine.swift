import Foundation

// MARK: - Remote `zestConfig` model (zestCollectorConfigSchema parity)

/// `zestPlatformPresetSchema` wire values.
public enum AnalyticsPlatformPreset: String, Codable, Sendable {
    case auto, shopify, woocommerce, ikas, ticimax, tsoft, ideasoft
}

/// `zestConsentModeSchema` wire values.
public enum AnalyticsConsentMode: String, Codable, Sendable {
    case explicitOptIn = "explicit_opt_in"
    case cmpCookiebot = "cmp_cookiebot"
    case cmpOnetrust = "cmp_onetrust"
    case autoGrant = "auto_grant"
}

/// `zestPageRuleSchema` — a screen classification rule.
public struct AnalyticsPageRule: Codable, Sendable {
    public let pageType: String
    public let matchSource: String
    public let matchTarget: String
    public let priority: String?

    enum CodingKeys: String, CodingKey {
        case pageType = "page_type"
        case matchSource = "match_source"
        case matchTarget = "match_target"
        case priority
    }
}

/// `zestEventTriggerRuleSchema` — a touch/data-layer trigger rule.
public struct AnalyticsEventTriggerRule: Codable, Sendable {
    public let event: String
    public let triggerType: String
    public let attrName: String?
    public let value: String

    enum CodingKeys: String, CodingKey {
        case event
        case triggerType = "trigger_type"
        case attrName = "attr_name"
        case value
    }
}

/// `zestFieldExtractorRuleSchema` — a field extraction rule.
public struct AnalyticsFieldExtractorRule: Codable, Sendable {
    public let targetField: String
    public let sourceType: String
    public let key: String
    public let transform: String?
    public let priority: String?

    enum CodingKeys: String, CodingKey {
        case targetField = "target_field"
        case sourceType = "source_type"
        case key
        case transform
        case priority
    }
}

/// `zestCollectorConfigSchema` — the `zestConfig` node of
/// `/api/widget-config/{agentId}?platform=ios`. Unknown fields are skipped
/// by Codable (forward-compatible; zod `.strict()` is not emulated).
public struct AnalyticsCollectorConfig: Codable, Sendable {
    public let enabled: Bool
    public let consentMode: AnalyticsConsentMode?
    public let captureQuery: Bool?
    public let idleTimeoutMs: Int?
    public let platformPreset: AnalyticsPlatformPreset?
    public let pageRules: [AnalyticsPageRule]?
    public let eventTriggers: [AnalyticsEventTriggerRule]?
    public let fieldExtractors: [AnalyticsFieldExtractorRule]?
    public let endpoint: String?
    public let autoTrackScreens: Bool?
    public let autoTrackTouches: Bool?
    public let autoHookFirebase: Bool?

    enum CodingKeys: String, CodingKey {
        case enabled
        case consentMode = "consent_mode"
        case captureQuery = "capture_query"
        case idleTimeoutMs = "idle_timeout_ms"
        case platformPreset = "platform_preset"
        case pageRules = "page_rules"
        case eventTriggers = "event_triggers"
        case fieldExtractors = "field_extractors"
        case endpoint
        case autoTrackScreens = "auto_track_screens"
        case autoTrackTouches = "auto_track_touches"
        case autoHookFirebase = "auto_hook_firebase"
    }

    /// JSON parse — nil on malformed input (schema-violating `enabled` etc.).
    public static func parse(_ json: [String: Any]) -> AnalyticsCollectorConfig? {
        guard JSONSerialization.isValidJSONObject(json),
              let data = try? JSONSerialization.data(withJSONObject: json) else { return nil }
        return try? JSONDecoder().decode(AnalyticsCollectorConfig.self, from: data)
    }
}

/// Combined view of `page_rules + event_triggers + field_extractors` — the
/// type stored on `LoopsAIAnalytics.Core.remoteRules`.
public struct AnalyticsCollectorRules: Codable, Sendable {
    public let pageRules: [AnalyticsPageRule]
    public let eventTriggers: [AnalyticsEventTriggerRule]
    public let fieldExtractors: [AnalyticsFieldExtractorRule]

    public init(config: AnalyticsCollectorConfig) {
        self.pageRules = Array((config.pageRules ?? []).prefix(30))
        self.eventTriggers = Array((config.eventTriggers ?? []).prefix(30))
        self.fieldExtractors = Array((config.fieldExtractors ?? []).prefix(30))
    }
}

// MARK: - Native rules engine

/// Web `rules-engine.ts` counterpart — same rule vocabulary, native signals:
/// `url_path_*` → screen path + deep-link query; `dom_*`/`click_*` →
/// UIView/accessibility hierarchy; `datalayer_event_name` → canonical
/// dispatcher event name; `confirm_*` → screen path + heading texts
/// (dual-gated).
final class RulesEngine {
    let rules: AnalyticsCollectorRules

    /// Order-confirmation negative guard — refund/cancel/error headings are
    /// not confirmations (web `FAILURE_HEADING_RE` parity; `al[ıi]?n` covers
    /// the Turkish dotted-ı family).
    private static let failureHeadingRe = try? NSRegularExpression(
        pattern: #"hata|error|fail|ba[şs]ar[ıi]s[ıi]z|iade|iptal|refund|cancel|declin|[öo]deme\s*al[ıi]?namad"#,
        options: .caseInsensitive)

    /// Confirmation heading positive pattern — TR/EN thank-you/confirm family.
    private static let confirmHeadingRe = try? NSRegularExpression(
        pattern: #"teşekkür|tesekkur|thank ?you|sipariş\w*\s*al[ıi]?n\w*|order\w*\s*(confirm|receiv|complet|success)|sat[ıi]?n al"#,
        options: .caseInsensitive)

    init(rules: AnalyticsCollectorRules) {
        self.rules = rules
    }

    // MARK: - Page rules

    /// First matching `page_type` over the screen `path` + optional deep-link
    /// URL + visible class/identifier candidates. `override` rules run before
    /// `fallback` (web parity).
    func matchPageType(
        path: String,
        deepLinkURL: URL?,
        classNames: [String],
        identifiers: [String]
    ) -> String? {
        let sorted = rules.pageRules.sorted {
            ($0.priority ?? "fallback") == "override" && ($1.priority ?? "fallback") != "override"
        }
        for rule in sorted {
            if matchesPage(rule, path: path, deepLinkURL: deepLinkURL, classNames: classNames, identifiers: identifiers) {
                return rule.pageType
            }
        }
        return nil
    }

    private func matchesPage(
        _ rule: AnalyticsPageRule,
        path: String,
        deepLinkURL: URL?,
        classNames: [String],
        identifiers: [String]
    ) -> Bool {
        let target = rule.matchTarget.lowercased()
        switch rule.matchSource {
        case "url_path_contains":
            return path.lowercased().contains(target)
        case "url_path_prefix":
            // Segment-boundary prefix: "/p" must not match "/profile". A
            // target already ending in "/" ("/p/", "/") is already
            // segment-bounded — requiring one more "/" after it would
            // reject every descendant ("/p/42", any non-root path).
            let p = path.lowercased()
            guard p.hasPrefix(target) else { return false }
            if target.hasSuffix("/") { return true }
            return p.count == target.count || p[p.index(p.startIndex, offsetBy: target.count)] == "/"
        case "url_query_param":
            guard let url = deepLinkURL,
                  let comps = URLComponents(url: url, resolvingAgainstBaseURL: false),
                  let items = comps.queryItems else { return false }
            return items.contains { $0.name.lowercased() == target }
        case "dom_class_exists":
            return classNames.contains { $0.lowercased().contains(target) }
        case "dom_id_exists":
            return identifiers.contains { $0 == rule.matchTarget }
        default:
            return false
        }
    }

    // MARK: - Triggers (touch & data-layer)

    /// Event name matching the touched control's text/identifier/class
    /// candidates.
    func matchTouchEvent(
        buttonText: String?,
        identifier: String?,
        className: String
    ) -> String? {
        let text = buttonText?.lowercased()
        for rule in rules.eventTriggers {
            switch rule.triggerType {
            case "click_button_text":
                if let text, text.contains(rule.value.lowercased()) { return rule.event }
            case "click_id_equals":
                if identifier == rule.value { return rule.event }
            case "click_data_attr_equals":
                // `attr_name` maps to `accessibilityIdentifier` on native;
                // an empty value is an existence check (web parity).
                if let attr = rule.attrName, identifier == attr,
                   rule.value.isEmpty || identifier == rule.value { return rule.event }
            case "click_class_contains":
                if className.lowercased().contains(rule.value.lowercased()) { return rule.event }
            default:
                break
            }
        }
        return nil
    }

    /// `datalayer_event_name` rule — maps a canonical/host/Firebase event
    /// name to a Loops AI Analytics event (e.g. `purchase` →
    /// `purchase_completed`).
    func matchDataLayerEvent(name: String) -> String? {
        for rule in rules.eventTriggers where rule.triggerType == "datalayer_event_name" {
            if rule.value == name { return rule.event }
        }
        return nil
    }

    /// Dual-gated order confirmation — the path matches a
    /// `confirm_url_contains` rule, or a heading matches both
    /// `confirm_heading_contains` and the positive pattern; any failure
    /// heading vetoes.
    func isOrderConfirmation(path: String, headingTexts: [String]) -> Bool {
        let hasUrlRule = rules.eventTriggers.contains {
            $0.triggerType == "confirm_url_contains" &&
            path.lowercased().contains($0.value.lowercased())
        }
        let headingRules = rules.eventTriggers.filter { $0.triggerType == "confirm_heading_contains" }
        let headingHit = !headingRules.isEmpty && headingTexts.contains { text in
            guard matches(Self.confirmHeadingRe, in: text) else { return false }
            let lower = text.lowercased()
            return headingRules.contains { rule in
                rule.value.isEmpty || lower.contains(rule.value.lowercased())
            }
        }

        for text in headingTexts where matches(Self.failureHeadingRe, in: text) {
            return false
        }
        return hasUrlRule || headingHit
    }

    // MARK: - Field extractors

    /// `field_extractors` — extracts target fields from
    /// `url_path_segment`/`url_query_param`/`datalayer_path` sources
    /// (`dom_*` sources are handled best-effort by the touch resolver).
    /// `override` priority wins over `fallback`.
    func extractFields(
        path: String,
        deepLinkURL: URL?,
        datalayerEvent: [String: Any]?
    ) -> [String: String] {
        var out: [String: String] = [:]
        for rule in rules.fieldExtractors {
            guard out[rule.targetField] == nil || (rule.priority ?? "fallback") == "override" else { continue }
            guard let raw = rawValue(for: rule, path: path, deepLinkURL: deepLinkURL, datalayerEvent: datalayerEvent)
            else { continue }
            if let value = applyTransform(raw, rule.transform ?? "none"), !value.isEmpty {
                out[rule.targetField] = value
            }
        }
        return out
    }

    func enrichPayload(_ payload: [String: Any], path: String, deepLinkURL: URL? = nil) -> [String: Any] {
        guard !rules.fieldExtractors.isEmpty else { return payload }
        var out = payload
        for rule in rules.fieldExtractors {
            let key = Self.canonicalTargetKey(rule.targetField)
            let isOverride = (rule.priority ?? "fallback") == "override"
            guard let raw = rawValue(for: rule, path: path, deepLinkURL: deepLinkURL, datalayerEvent: payload),
                  let value = applyTransform(raw, rule.transform ?? "none"),
                  !value.isEmpty
            else { continue }
            if rule.targetField.hasPrefix("item.") {
                out = applyToFirstItem(out, key: key, value: value, override: isOverride)
            } else {
                guard isOverride || out[key] == nil else { continue }
                out[key] = value
            }
        }
        return out
    }

    /// `item.*` targets apply inside the nested item dict the collector
    /// actually parses (`item` → `items[0]` → `ecommerce.items[0]`), not as a
    /// flattened outer key the parser would never read.
    private func applyToFirstItem(
        _ payload: [String: Any], key: String, value: String, override: Bool
    ) -> [String: Any] {
        func apply(into dict: [String: Any]) -> [String: Any] {
            var d = dict
            guard override || d[key] == nil else { return d }
            d[key] = value
            return d
        }
        var out = payload
        if let item = out["item"] as? [String: Any] {
            out["item"] = apply(into: item)
        } else if var items = out["items"] as? [[String: Any]], !items.isEmpty {
            items[0] = apply(into: items[0])
            out["items"] = items
        } else if var ecom = out["ecommerce"] as? [String: Any],
                  var items = ecom["items"] as? [[String: Any]], !items.isEmpty {
            items[0] = apply(into: items[0])
            ecom["items"] = items
            out["ecommerce"] = ecom
        } else {
            out["item"] = [key: value]
        }
        return out
    }

    private static func canonicalTargetKey(_ targetField: String) -> String {
        switch targetField {
        case "item.product_id", "product_code": return "product_id"
        case "item.item_id": return "item_id"
        case "item.product_main_id": return "product_main_id"
        case "item.sku": return "sku"
        case "item.name": return "item_name"
        case "item.category": return "item_category"
        case "item.brand": return "item_brand"
        case "item.variant": return "item_variant"
        case "item.price": return "price"
        case "item.currency", "purchase.currency", "cart.currency": return "currency"
        case "item.quantity": return "quantity"
        case "purchase.transaction_id", "tx": return "transaction_id"
        case "purchase.value", "cart.value": return "value"
        default: return targetField
        }
    }

    private func rawValue(
        for rule: AnalyticsFieldExtractorRule,
        path: String,
        deepLinkURL: URL?,
        datalayerEvent: [String: Any]?
    ) -> String? {
        switch rule.sourceType {
        case "url_path_segment":
            return pathSegment(of: path, key: rule.key)
        case "url_query_param":
            guard let url = deepLinkURL,
                  let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems
            else { return nil }
            return items.first { $0.name == rule.key }?.value
        case "datalayer_path":
            return datalayerValue(datalayerEvent, path: rule.key)
        case "dom_id_text":
            // Native view-hierarchy snapshot (AutoTracker) — identifier →
            // visible text. `dom_data_attr` maps to accessibility labels.
            if let ids = datalayerEvent?["__dom_ids"] as? [String: String] { return ids[rule.key] }
            return datalayerValue(datalayerEvent, path: rule.key)
        case "dom_class_text":
            if let cls = datalayerEvent?["__dom_classes"] as? [String: String] { return cls[rule.key] }
            return datalayerValue(datalayerEvent, path: rule.key)
        case "dom_data_attr":
            if let attrs = datalayerEvent?["__dom_attrs"] as? [String: String] { return attrs[rule.key] }
            return datalayerValue(datalayerEvent, path: rule.key)
        default:
            return nil
        }
    }

    private func pathSegment(of path: String, key: String) -> String? {
        let segs = path.split(separator: "/").map(String.init)
        switch key {
        case "first": return segs.first
        case "second": return segs.count > 1 ? segs[1] : nil
        case "last": return segs.last
        case "after_p_dash":
            // ".../p-12345" → "12345" (web parity).
            guard let last = segs.last, let dash = last.lastIndex(of: "-"),
                  last[..<dash].lowercased().hasSuffix("p") else { return nil }
            return String(last[last.index(after: dash)...])
        default:
            guard let idx = Int(key), idx >= 0, idx < segs.count else { return nil }
            return segs[idx]
        }
    }

    private func datalayerValue(_ event: [String: Any]?, path: String) -> String? {
        guard let event else { return nil }
        // "a.b[0].c" → ["a","b","0","c"]; forbidden segments are already
        // blocked by the web schema and rejected here too.
        let normalized = path.replacingOccurrences(
            of: #"\[(\d+)\]"#, with: ".$1",
            options: .regularExpression
        )
        let segments = normalized.split(separator: ".").map(String.init)
        guard !segments.isEmpty, segments.count <= 10,
              !segments.contains(where: { ["__proto__", "constructor", "prototype"].contains($0) })
        else { return nil }
        var current: Any = event
        for seg in segments {
            if let dict = current as? [String: Any], let next = dict[seg] {
                current = next
            } else if let arr = current as? [Any], let idx = Int(seg), arr.indices.contains(idx) {
                current = arr[idx]
            } else {
                return nil
            }
        }
        if let s = current as? String { return s }
        if let n = current as? NSNumber { return n.stringValue }
        return nil
    }

    private func applyTransform(_ raw: String, _ transform: String) -> String? {
        switch transform {
        case "none": return raw
        case "before_dash": return raw.components(separatedBy: "-").first
        case "after_dash":
            guard let dash = raw.firstIndex(of: "-") else { return nil }
            return String(raw[raw.index(after: dash)...])
        case "digits_only":
            let digits = raw.filter(\.isNumber)
            return digits.isEmpty ? nil : digits
        case "parse_price":
            return Sanitizer.parseNumber(raw).map { String($0) }
        case "uppercase": return raw.uppercased()
        default: return raw
        }
    }

    private func matches(_ re: NSRegularExpression?, in text: String) -> Bool {
        guard let re else { return false }
        return re.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
    }
}
