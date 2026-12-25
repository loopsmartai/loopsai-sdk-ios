import Foundation

/// Deep-link UTM attribution — the native analogue of web
/// `extractSessionAttribution` (deep link `openURL` → `app_session_start`).
///
/// The app (or `AnalyticsAutoTracker`'s `openURL` observer) feeds inbound deep
/// links via ``LoopsAIAnalytics/captureDeepLink(_:)``; the next
/// `app_session_start` carries the captured `utm_*` / click-id fields in its
/// properties. Values are bounded + sanitized like any other property.
final class SessionAttribution: @unchecked Sendable {
    static let shared = SessionAttribution()

    private static let utmKeys = ["utm_source", "utm_medium", "utm_campaign", "utm_term", "utm_content"]
    private static let clickIdKeys = ["gclid", "fbclid", "ttclid", "msclkid"]

    private var params: [String: String] = [:]
    private var lastURLString: String?
    private let queue = DispatchQueue(label: "com.loopsai.analytics.attribution")

    /// Last inbound deep link (raw string) — `url_query_param` rule source.
    var lastDeepLinkURL: String? {
        queue.sync { lastURLString }
    }

    /// Parse a deep link for UTM/click-id params; latest capture wins.
    /// The raw URL is retained as `url_query_param` field-extractor context
    /// until the next deep link arrives.
    func captureDeepLink(_ url: URL) {
        queue.sync { lastURLString = url.absoluteString }
        guard let comps = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let items = comps.queryItems, !items.isEmpty else { return }
        var found: [String: String] = [:]
        for item in items {
            let key = item.name.lowercased()
            guard let value = item.value, !value.isEmpty else { continue }
            if Self.utmKeys.contains(key) {
                found[key] = Sanitizer.safeCode(value, max: 100)
            } else if Self.clickIdKeys.contains(key) {
                // Click ids themselves are never sent — only which network
                // they came from (`click_id_type`), web parity.
                found["click_id_type"] = key
            }
        }
        if !found.isEmpty {
            queue.sync { params.merge(found) { _, new in new } }
        }
    }

    /// Property set to attach to `app_session_start`; `[:]` when empty.
    /// Consume-on-read: a deep link attributes the session it opened, not
    /// every later `app_session_start` in the process lifetime.
    func consume() -> [String: String] {
        queue.sync { defer { params.removeAll() }; return params }
    }

    /// Referrer/host hint (e.g. `UIApplication` delegate referrer URL).
    func setReferrerType(_ type: String) {
        queue.sync { params["referrer_type"] = Sanitizer.safeCode(type, max: 60) ?? "unknown" }
    }

    func clear() {
        queue.sync { params.removeAll(); lastURLString = nil }
    }
}
