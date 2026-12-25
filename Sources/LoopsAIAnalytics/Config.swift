import Foundation

/// Loops AI Analytics collector configuration — the native analogue of the
/// web collector's config object.
public struct LoopsAIAnalyticsConfig: Sendable {
    /// Merchant agent id — required.
    public let agentId: String
    /// Event receiver base URL — required. Production is
    /// `https://ingest.loopsai.com`; the coordinator resolves it automatically.
    public let apiBaseURL: URL
    /// Consent gate — when `false`, nothing is collected or sent until
    /// ``LoopsAIAnalytics/setConsent(_:)`` grants it. Mirrors web `consent_given`.
    public let consentGiven: Bool
    /// Session idle timeout in seconds (default 30 min). A gap longer than
    /// this rotates `site_session_id` and emits `app_session_start`.
    public let idleTimeout: TimeInterval
    /// When `true`, `trackSearchSubmit` may carry the raw query (bounded,
    /// email/phone-like values dropped). Default `false` — only `query_length`.
    public let captureQuery: Bool
    public let autoTrackScreens: Bool
    public let autoTrackTouches: Bool
    public let debug: Bool

    public init(
        agentId: String,
        apiBaseURL: URL,
        consentGiven: Bool,
        idleTimeout: TimeInterval = 30 * 60,
        captureQuery: Bool = false,
        autoTrackScreens: Bool = true,
        autoTrackTouches: Bool = false,
        debug: Bool = false
    ) {
        self.agentId = agentId
        self.apiBaseURL = apiBaseURL
        self.consentGiven = consentGiven
        self.idleTimeout = idleTimeout
        self.captureQuery = captureQuery
        self.autoTrackScreens = autoTrackScreens
        self.autoTrackTouches = autoTrackTouches
        self.debug = debug
    }
}

/// Host overrides carried on `LoopsAnalyticsConfig.loopsAIAnalytics`. Every
/// `nil` field defers to the remote `zestConfig` decision; set fields win.
public struct LoopsAIAnalyticsOptions: Sendable {
    /// `nil` → remote `enabled` decides; `false` → never start; `true` → start
    /// without waiting for the remote decision.
    public var enabled: Bool?
    /// `nil` → remote `endpoint`, then the environment's default ingest host.
    public var endpoint: URL?
    /// `nil` → remote `consent_mode` (`auto_grant` counts as granted) or a
    /// later `setAnalyticsConsent` call.
    public var consentGiven: Bool?
    /// `nil` → remote `capture_query`; the raw search term is only carried
    /// when opted in.
    public var captureQuery: Bool?
    public var autoTrackScreens: Bool
    public var autoTrackTouches: Bool
    public var autoHookFirebase: Bool

    public init(
        enabled: Bool? = nil,
        endpoint: URL? = nil,
        consentGiven: Bool? = nil,
        captureQuery: Bool? = nil,
        autoTrackScreens: Bool = true,
        autoTrackTouches: Bool = false,
        autoHookFirebase: Bool = false
    ) {
        self.enabled = enabled
        self.endpoint = endpoint
        self.consentGiven = consentGiven
        self.captureQuery = captureQuery
        self.autoTrackScreens = autoTrackScreens
        self.autoTrackTouches = autoTrackTouches
        self.autoHookFirebase = autoHookFirebase
    }
}
