import Foundation

/// Payload hygiene — port of the web collector's `core/sanitizer.ts`.
///
/// Same contract as web: no free text, no PII-shaped values, bounded lengths.
/// Merchant-supplied properties pass through this before they reach the wire —
/// it is defense-in-depth, not a trusted boundary.
enum Sanitizer {

    // MARK: - String bounds

    /// Trim + cap; returns nil for empty/non-string. Port of `boundedString`.
    static func boundedString(_ value: Any?, max: Int = 200) -> String? {
        guard let s = value as? String else { return nil }
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        if t.isEmpty { return nil }
        return t.count > max ? String(t.prefix(max)) : t
    }

    /// Bounded + email/phone-like values dropped. For predefined option values
    /// (select/radio), never free text. Port of `safeCode`.
    static func safeCode(_ value: Any?, max: Int = 60) -> String? {
        guard let s = boundedString(value, max: max) else { return nil }
        if matches(emailRe, s) || matches(longDigitsRe, s) { return nil }
        return s
    }

    static func safeProductCode(_ value: Any?, max: Int = 120) -> String? {
        guard let s = boundedString(value, max: max) else { return nil }
        if matches(emailRe, s) || !matches(safeProductCodeRe, s) { return nil }
        return s
    }

    /// Bounded free text with only email-shaped values dropped — unlike
    /// `safeCode`, a model number or variant label is free to contain a long
    /// digit run (product names/variants are not phone numbers).
    static func safeText(_ value: Any?, max: Int = 200) -> String? {
        guard let s = boundedString(value, max: max) else { return nil }
        return matches(emailRe, s) ? nil : s
    }

    // MARK: - Path sanitize (port of sanitizePathname)

    private static let sensitiveRouteKeys: Set<String> = [
        "account", "my-account", "profile", "user", "users", "customer", "customers",
        "member", "members", "patient", "patients", "lead", "leads", "me", "u",
        "order", "orders", "order_id", "order-id", "order-confirmation", "order-received",
        "thank-you", "invoice", "invoices", "receipt", "token", "access-token", "api-token",
        "reset", "reset-password", "password-reset", "invite", "verify", "verification",
        "verify-email", "email-verification", "confirm", "confirmation", "unsubscribe",
        "subscription", "subscriptions", "track", "tracking", "auth", "session",
        "email", "phone", "user_id", "user-id", "customer_id", "customer-id",
        // TR routes
        "hesap", "hesabim", "hesabım", "profil", "uye", "üye", "uyelik", "üyelik",
        "musteri", "müşteri", "kullanici", "kullanıcı", "siparis", "sipariş",
        "siparislerim", "siparişlerim", "sifre", "şifre", "sifre-sifirla", "şifre-sıfırla",
        "sifremi-unuttum", "dogrulama", "doğrulama", "davet", "fatura", "faturalar",
        "takip", "kargo-takip", "abonelik", "sepetim",
        // TR order-confirmation / thank-you routes — later path segments may
        // carry order numbers or personal data.
        "siparis-onay", "siparis-onayi", "sipariş-onayı",
        "siparis-sonuc", "siparis-sonucu", "odeme-sonuc", "odeme-sonucu",
        "tesekkur", "tesekkurler", "teşekkür", "teşekkürler",
    ]

    private static let identifierPatterns: [NSRegularExpression] = [
        (#"^\+?[\d(). -]{7,}$"#, []),
        (#"^\d{5,}$"#, []),
        (#"^[0-9a-f]{8}-[0-9a-f-]{27,}$"#, .caseInsensitive),
        (#"^[0-9a-f]{16,}$"#, .caseInsensitive),
        (#"^(?=.*[a-z])(?=.*[A-Z])(?=.*\d)[a-zA-Z0-9_-]{20,}$"#, []),
        (#"^(?=.*\d)[a-zA-Z0-9]{20,}$"#, []),
        (#"^[a-zA-Z0-9]{24,}$"#, []),
        (#"^[a-zA-Z0-9_-]{40,}$"#, []),
    ].map { try! NSRegularExpression(pattern: $0.0, options: $0.1) }

    private static func looksLikeIdentifier(_ segment: String) -> Bool {
        if matches(emailRe, segment) { return true }
        if segment.filter({ $0.isNumber }).count >= 6 { return true }
        return identifierPatterns.contains { matches($0, segment) }
    }

    /// `/`-prefixed, query/hash-free route with sensitive segments redacted.
    /// Output contract: starts with `/`, no `?`/`#`, ≤200 chars.
    static func sanitizePath(_ path: String) -> String {
        // Accept both "products/42" and "/products/42"; strip any scheme/host.
        var p = path
        if p.range(of: "://") != nil {
            if let comps = URLComponents(string: p) {
                p = comps.percentEncodedPath.isEmpty ? "/" : comps.percentEncodedPath
            } else {
                if let q = p.firstIndex(of: "?") { p = String(p[..<q]) }
                if let h = p.firstIndex(of: "#") { p = String(p[..<h]) }
                if let schemeRange = p.range(of: "://") {
                    p = String(p[schemeRange.upperBound...])
                    p = p.firstIndex(of: "/").map { String(p[$0...]) } ?? "/"
                }
            }
        }
        if let q = p.firstIndex(of: "?") { p = String(p[..<q]) }
        if let h = p.firstIndex(of: "#") { p = String(p[..<h]) }

        let segments = p.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        var redactRest = false
        let safeSegments = segments.prefix(12).map { raw -> String in
            let segment = raw.removingPercentEncoding ?? raw
            let lower = segment.lowercased()
            if redactRest { return ":redacted" }
            if sensitiveRouteKeys.contains(lower) {
                redactRest = true
                return lower
            }
            if looksLikeIdentifier(segment) { return ":redacted" }
            let stripped = segment.replacingOccurrences(of: "[/?#\\\\]", with: "", options: .regularExpression)
            return boundedString(stripped, max: 60) ?? ":redacted"
        }
        let safePath = "/" + safeSegments.joined(separator: "/")
        return safePath.count > 200 ? String(safePath.prefix(197)) + "..." : safePath
    }

    // MARK: - Properties hygiene (port of sanitizeWidgetProperties)

    private static let maxNameLen = 80
    private static let maxPropKeys = 60
    private static let maxKeyLen = 60
    private static let maxStringLen = 120
    private static let maxItems = 20
    private static let maxItemKeys = 20
    private static let maxVariantIds = 20
    private static let maxPropsBytes = 8 * 1024

    private static let safeKeyRe = try! NSRegularExpression(pattern: #"^[A-Za-z0-9_.:-]+$"#)
    private static let denyKeyRe = try! NSRegularExpression(
        pattern: #"(^|[_.:-])(e[_-]?mail|phone|tel|mobile|password|passwd|secret|token|auth|ssn|card|iban|address|adres|street|postcode|zip|latitude|longitude|lat|lng|coordinates?|url|uri|href|link|referrer|path|image|thumbnail|src|name|search|query|q|keyword|message|prompt|question|answer|reply|comment|text|utterance|input)($|[_.:-])"#,
        options: .caseInsensitive
    )
    private static let countKeyRe = try! NSRegularExpression(pattern: #"_(length|count|len)$"#)
    private static let safeNameKeyRe = try! NSRegularExpression(pattern: #"^(item_name|item_list_name|list_name|promotion_name|creative_name)$"#)
    private static let safePropertyKeys: Set<String> = [
        "search_source", "is_search_mode", "is_product_search", "is_auto_message",
        "message_id", "card_action", "product_card_id", "link_type", "link_domain",
        "click_source", "question_source",
    ]

    /// camelCase boundary: `denyKeyRe` only sees delimiter-split tokens, so
    /// `shippingAddress` / `firstName` are delimited before the check.
    private static func delimitKey(_ k: String) -> String {
        k.replacingOccurrences(of: #"([a-z0-9])([A-Z])"#, with: "$1_$2", options: .regularExpression)
    }

    private static let emailRe = try! NSRegularExpression(
        pattern: #"[\w.+-]+@[\w.-]+\.[a-z]{2,}"#, options: .caseInsensitive
    )
    private static let longDigitsRe = try! NSRegularExpression(
        pattern: #"\d[\d\s().-]{8,}\d"#
    )
    // Barcodes (10–14 digits), Shopify variant ids and numeric product codes
    // look like long numbers but aren't phones — the longDigitsRe guard is
    // skipped for these keys.
    private static let safeIdValueKeys: Set<String> = [
        "item_id", "product_id", "product_main_id", "sku", "conversation_id",
        "message_id", "outfit_id", "transaction_id", "widget_config_version",
        "agent_version",
    ]
    private static let safeProductCodeRe = try! NSRegularExpression(
        pattern: #"^[A-Za-z0-9_.:/-]{1,120}$"#
    )
    private static let forbiddenPropKeys: Set<String> = ["__proto__", "constructor", "prototype"]

    private static func matches(_ re: NSRegularExpression, _ s: String) -> Bool {
        re.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)) != nil
    }

    /// nil = drop the value (JS `undefined` semantics). NSNull never reaches
    /// the wire — web `compact` drops null fields.
    private static func cleanPrimitive(_ v: Any, key: String? = nil) -> Any? {
        switch v {
        case is NSNull: return NSNull()
        case let n as NSNumber:
            // `NSNumber(value: 0/1)` bridges to `Bool` too (CFBoolean toll-free
            // bridging) — check the CF type, not `as? Bool`, or a numeric 0/1
            // (price, position, …) silently turns into false/true.
            if CFGetTypeID(n) == CFBooleanGetTypeID() { return n.boolValue }
            let d = n.doubleValue
            return d.isFinite ? n : nil
        case let s as String:
            if matches(emailRe, s) { return nil }
            let skipLongDigits =
                key.map { safeIdValueKeys.contains($0) } == true &&
                matches(safeProductCodeRe, s)
            if !skipLongDigits && matches(longDigitsRe, s) { return nil }
            return s.count > maxStringLen ? String(s.prefix(maxStringLen)) : s
        default: return nil   // objects/arrays: drop
        }
    }

    /// `variant_ids`: every variant code of the product (the backend appends
    /// them to `match_keys`). Strings matching the safe product-code shape,
    /// deduped, at most 20.
    private static func cleanVariantIds(_ v: Any) -> [String]? {
        guard let arr = v as? [Any] else { return nil }
        var out: [String] = []
        for x in arr {
            guard let s = x as? String else { continue }
            let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
            if !matches(safeProductCodeRe, t) || out.contains(t) { continue }
            out.append(t)
            if out.count >= maxVariantIds { break }
        }
        return out.isEmpty ? nil : out
    }

    private static func cleanItem(_ raw: Any) -> [String: Any]? {
        guard let dict = raw as? [String: Any] else { return nil }
        var out: [String: Any] = [:]
        var n = 0
        for (k, v) in dict {
            if n >= maxItemKeys { break }
            if forbiddenPropKeys.contains(k) || k.count > maxKeyLen || !matches(safeKeyRe, k) { continue }
            if k == "variant_ids" {
                if let ids = cleanVariantIds(v) { out["variant_ids"] = ids; n += 1 }
                continue
            }
            if matches(denyKeyRe, delimitKey(k)) && !matches(safeNameKeyRe, k) { continue }
            guard let c = cleanPrimitive(v, key: k) else { continue }
            out[k] = c
            n += 1
        }
        if out["category"] == nil, let itemCategory = out["item_category"] as? String {
            out["category"] = itemCategory
        }
        return n > 0 ? out : nil
    }

    /// Sanitize merchant-supplied `properties`: primitives only + bounded
    /// `items[]`. Returns a dict safe for the wire. Port of the host-side
    /// `sanitizeWidgetProperties` — same limits, same deny rules.
    static func sanitizeProperties(_ raw: [String: Any]) -> [String: Any] {
        var out: [String: Any] = [:]
        var itemsTruncated = false
        for (k, v) in raw {
            if forbiddenPropKeys.contains(k) || k.count > maxKeyLen || !matches(safeKeyRe, k) { continue }
            if matches(countKeyRe, k) {
                if let n = v as? NSNumber, n.doubleValue.isFinite { out[k] = n }
                continue
            }
            if matches(denyKeyRe, delimitKey(k)) && !matches(safeNameKeyRe, k) && !safePropertyKeys.contains(k) { continue }
            if k == "items" {
                if let arr = v as? [Any] {
                    out["items"] = arr.prefix(maxItems).compactMap(cleanItem)
                    // Truncated rows: the backend must not prorate `value`
                    // over the surviving 20 lines.
                    if arr.count > maxItems { itemsTruncated = true }
                }
                continue
            }
            // An incoming `items_truncated` flag can't override the computed
            // true; otherwise it's preserved (backend safeguard).
            if k == "items_truncated" {
                if v as? Bool == true { itemsTruncated = true }
                continue
            }
            if k == "variant_ids" {
                if let ids = cleanVariantIds(v) { out["variant_ids"] = ids }
                continue
            }
            if k == "item" {
                if let it = cleanItem(v) { out["item"] = it }
                continue
            }
            if let c = cleanPrimitive(v, key: k) { out[k] = c }
        }
        if itemsTruncated { out["items_truncated"] = true }
        if jsonByteSize(out) > maxPropsBytes {
            out.removeValue(forKey: "items")
            out.removeValue(forKey: "item")
            if jsonByteSize(out) > maxPropsBytes {
                return ["truncated": true]
            }
        }
        return out
    }

    /// Ingest's property-key ceiling. Overflowing tail keys are dropped;
    /// `items` and the truncation flags are kept so the event isn't rejected
    /// wholesale. Port of `enforcePropKeyBudget`.
    private static let propKeyBudgetEssentials: Set<String> = ["items", "items_truncated", "truncated"]

    static func enforcePropKeyBudget(_ props: [String: Any], max: Int = 60) -> [String: Any] {
        // Sorted so which non-essential keys survive the cap is deterministic
        // (Swift dict order is randomized — unsorted iteration dropped a
        // different random set every run).
        let keys = props.keys.sorted()
        if keys.count <= max { return props }
        var room = max - keys.filter { propKeyBudgetEssentials.contains($0) }.count
        var out: [String: Any] = [:]
        for k in keys {
            if propKeyBudgetEssentials.contains(k) { out[k] = props[k]; continue }
            if room <= 0 { continue }
            out[k] = props[k]
            room -= 1
        }
        return out
    }

    private static let safeIdRe = try! NSRegularExpression(pattern: #"^[A-Za-z0-9_-]{1,128}$"#)
    private static let reservedIdRe = try! NSRegularExpression(pattern: #"^__.*__$"#)

    static func isSafeId(_ value: String?) -> Bool {
        guard let s = value, !s.isEmpty else { return false }
        return matches(safeIdRe, s) && !matches(reservedIdRe, s)
    }

    private static let uuidRe = try! NSRegularExpression(
        pattern: #"^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$"#,
        options: .caseInsensitive
    )

    static func isUuid(_ value: String?) -> Bool {
        guard let s = value else { return false }
        return matches(uuidRe, s)
    }

    static func sanitizeEventName(_ name: String) -> String? {
        let t = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if t.isEmpty || t.count > maxNameLen || !matches(safeKeyRe, t) { return nil }
        return t
    }

    /// transaction_id normalization: DOM "#1001" and dataLayer "1001" are the
    /// same order. Leading/trailing whitespace and leading '#'s are stripped;
    /// email-shaped values are rejected. The backend applies the same rule.
    static func normalizeTransactionId(_ raw: String?) -> String? {
        guard let raw else { return nil }
        var v = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        while v.hasPrefix("#") { v.removeFirst() }
        v = v.trimmingCharacters(in: .whitespacesAndNewlines)
        if v.isEmpty || matches(emailRe, v) { return nil }
        return v
    }

    /// Web `compact`: drop null / empty dict / empty array at every level.
    static func compact(_ value: Any) -> Any? {
        if value is NSNull { return nil }
        if let arr = value as? [Any] {
            let out = arr.compactMap { compact($0) }
            return out.isEmpty ? nil : out
        }
        if let dict = value as? [String: Any] {
            var out: [String: Any] = [:]
            for (k, v) in dict {
                if let c = compact(v) { out[k] = c }
            }
            return out.isEmpty ? nil : out
        }
        return value
    }

    static func jsonByteSize(_ obj: Any) -> Int {
        guard JSONSerialization.isValidJSONObject(obj),
              let data = try? JSONSerialization.data(withJSONObject: obj)
        else { return Int.max }
        return data.count
    }

    // MARK: - Number/currency helpers (port of core/utils.ts)

    /// ISO-4217 (3 letters) → uppercased; otherwise nil.
    static func normalizeCurrency(_ v: Any?) -> String? {
        guard let s = boundedString(v, max: 8) else { return nil }
        let up = s.uppercased()
        return up.range(of: #"^[A-Z]{3}$"#, options: .regularExpression) != nil ? up : nil
    }

    /// Locale-aware parse: "1.234,56" (tr), "1,234.56" (en), "999.95", "999,95".
    static func parseNumber(_ v: Any?) -> Double? {
        if let n = v as? NSNumber {
            let d = n.doubleValue
            return d.isFinite ? d : nil
        }
        guard let raw = v as? String else { return nil }
        let trimmed = raw.replacingOccurrences(of: #"[^\d.,-]"#, with: "", options: .regularExpression)
        if trimmed.isEmpty { return nil }
        let lastComma = trimmed.lastIndex(of: ",")
        let lastDot = trimmed.lastIndex(of: ".")
        var normalized = trimmed
        if lastComma != nil && lastDot != nil {
            if lastComma! > lastDot! {
                normalized = trimmed.replacingOccurrences(of: ".", with: "")
                    .replacingOccurrences(of: ",", with: ".")
            } else {
                normalized = trimmed.replacingOccurrences(of: ",", with: "")
            }
        } else if let comma = lastComma {
            let tail = trimmed[trimmed.index(after: comma)...]
            normalized = (tail.count == 1 || tail.count == 2)
                ? trimmed.replacingOccurrences(of: ",", with: ".")
                : trimmed.replacingOccurrences(of: ",", with: "")
        } else if let dot = lastDot {
            let tail = trimmed[trimmed.index(after: dot)...]
            let dots = trimmed.filter { $0 == "." }.count
            normalized = (dots == 1 && (tail.count == 1 || tail.count == 2))
                ? trimmed
                : trimmed.replacingOccurrences(of: ".", with: "")
        }
        guard let n = Double(normalized), n.isFinite else { return nil }
        return n
    }
}
