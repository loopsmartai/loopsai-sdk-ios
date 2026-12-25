import Foundation

/// Where the SDK loads the web runtime from (drives the bridge origin allowlist).
public enum LoopsEnvironment: Sendable, Equatable {
    case production            // chat.loopsai.com
    case custom(URL)           // self-host / on-prem (host added to the allowlist)

    var baseURL: URL {
        switch self {
        case .production: return URL(string: "https://chat.loopsai.com")!
        case .custom(let url): return url
        }
    }
}

public enum LoopsHeaderAction: String, Sendable, CaseIterable {
    case history, newChat, favorites, fittingRoom, cart
}

public struct LoopsHeaderLayout: Sendable, Equatable {
    public let left: [LoopsHeaderAction]
    public let right: [LoopsHeaderAction]

    public init(left: [LoopsHeaderAction] = [], right: [LoopsHeaderAction] = []) {
        self.left = left
        self.right = right
    }

    var payload: [String: [String]] {
        ["left": left.map(\.rawValue), "right": right.map(\.rawValue)]
    }
}

public struct LoopsAIChatConfig: Sendable {
    public let agentId: String
    public let environment: LoopsEnvironment
    public let locale: String?
    public let initialContext: LoopsAIChatContext?
    public let showCloseButton: Bool
    public let closeButtonSlotWidth: CGFloat
    public let headerLayout: LoopsHeaderLayout?
    public let features: LoopsFeatureFlags
    public let analytics: LoopsAnalyticsConfig

    /// Start a brand-new conversation instead of resuming the last one. When
    /// `true`, the first load skips `_lscid` and passes `fresh=true`, so the web
    /// runtime ignores any prior conversation (local + server). Use for entry
    /// points that should feel like a fresh start (e.g. an "Ask AI" search).
    public let startFresh: Bool

    /// Keep the chat's `WKWebView` warm across presentations so reopening is
    /// instant — the web runtime stays loaded in memory (no re-download, no JS
    /// re-execution, no re-bootstrap) and is reattached on the next open. The
    /// runtime also uses the persistent data store, so the HTTP cache / cookies /
    /// localStorage survive between opens regardless.
    /// Defaults to `true`. Set `false` to force a cold load each time (the warm
    /// engine is still bypassed) — e.g. for a kiosk that must reset per session.
    public let keepAliveEnabled: Bool

    /// Load the chat runtime even when the agent's web channel is inactive
    /// (staging / QA / design preview) — mirrors the web widget's `developmentMode`
    /// / `designMode`. Leave `false` in production so a disabled channel stays off.
    public let developmentMode: Bool
    public let designMode: Bool
    public let widgetVersion: String?
    public let previewToken: String?
    public let agentVersion: String?
    public let productQuestion: LoopsProductQuestion?
    public let entryPoint: String?
    public let initialSearchQuery: String?
    public let initialSearchProductsOnly: Bool

    public init(
        agentId: String,
        environment: LoopsEnvironment = .production,
        initialContext: LoopsAIChatContext? = nil,
        features: LoopsFeatureFlags = .default,
        analytics: LoopsAnalyticsConfig = .default,
        locale: String? = nil,
        showCloseButton: Bool = true,
        closeButtonSlotWidth: CGFloat = 36,
        headerLayout: LoopsHeaderLayout? = nil,
        startFresh: Bool = false,
        keepAliveEnabled: Bool = true,
        developmentMode: Bool = false,
        designMode: Bool = false,
        widgetVersion: String? = nil,
        previewToken: String? = nil,
        agentVersion: String? = nil,
        productQuestion: LoopsProductQuestion? = nil,
        entryPoint: String? = nil,
        initialSearchQuery: String? = nil,
        initialSearchProductsOnly: Bool = true
    ) {
        self.agentId = agentId
        self.environment = environment
        self.initialContext = initialContext
        self.features = features
        self.analytics = analytics
        self.locale = locale
        self.showCloseButton = showCloseButton
        self.closeButtonSlotWidth = closeButtonSlotWidth.isFinite ? max(0, closeButtonSlotWidth) : 36
        self.headerLayout = headerLayout
        self.startFresh = startFresh
        self.keepAliveEnabled = keepAliveEnabled
        self.developmentMode = developmentMode
        self.designMode = designMode
        self.widgetVersion = widgetVersion
        self.previewToken = previewToken
        self.agentVersion = agentVersion
        self.productQuestion = productQuestion
        self.entryPoint = entryPoint
        self.initialSearchQuery = initialSearchQuery
        self.initialSearchProductsOnly = initialSearchProductsOnly

        // Zero-touch analytics cold start: creating a config (any entry
        // point, even a pre-chat `fetchAvailability`-style probe) starts the
        // collector pipeline.
        LoopsAnalyticsCoordinator.shared.ensureStarted(
            agentId: agentId,
            environment: environment,
            analytics: analytics
        )
    }

    var baseURL: URL { environment.baseURL }

    /// Host the bridge must allow in addition to the canonical Loops hosts.
    var baseHost: String? { baseURL.host }

    /// Identity of the warm-engine bucket: same agent + origin + locale + header
    /// settings reuses the same kept-alive `WKWebView`. Different agents never share a runtime.
    var webCacheKey: String {
        "\(baseURL.absoluteString)|\(agentId)|\(normalizedLocale ?? "")|\(developmentMode ? "dev" : "prod")|\(normalizedWidgetVersion ?? "")|\(normalizedAgentVersion ?? "")|\(normalizedPreviewToken ?? "")|\(headerCacheKey)"
    }

    var normalizedWidgetVersion: String? {
        let trimmed = widgetVersion?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty ? nil : trimmed
    }

    var normalizedPreviewToken: String? {
        let trimmed = previewToken?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty ? nil : trimmed
    }

    var normalizedAgentVersion: String? {
        let trimmed = agentVersion?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty ? nil : trimmed
    }

    var normalizedInitialSearchQuery: String? {
        let trimmed = initialSearchQuery?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty ? nil : trimmed
    }

    static let reservedOpenSources: Set<String> = [
        "bubble", "search_escalation", "product_page", "product_view",
        "quick_question", "pdp_question", "product_question", "suggest_size",
        "size_guide", "sidebar_deep_link", "bottom_bar_deep_link",
        "bubble_deep_link", "deep_link"
    ]

    var normalizedEntryPoint: String? {
        guard let normalized = entryPoint?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              normalized.range(of: "^[a-z0-9][a-z0-9_-]{0,63}$", options: .regularExpression) != nil,
              !Self.reservedOpenSources.contains(normalized),
              !normalized.hasSuffix("_deep_link") else { return nil }
        return normalized
    }

    private var headerCacheKey: String {
        let slot = showCloseButton ? "\(closeButtonSlotWidth)" : "none"
        let layout = headerLayout.map { "\($0.left.map(\.rawValue))\($0.right.map(\.rawValue))" } ?? ""
        return "\(slot)|\(layout)"
    }

    /// The base language tag the web runtime matches on. Hosts routinely pass
    /// `Locale.current.identifier` (`tr_TR`), which the runtime would not
    /// recognise — and an unnormalized value would also split the warm-engine
    /// bucket between two spellings of the same language.
    var normalizedLocale: String? {
        guard let raw = locale?.trimmingCharacters(in: .whitespaces), !raw.isEmpty
        else { return nil }
        let parts = raw.split(whereSeparator: { $0 == "-" || $0 == "_" })
        guard let base = parts.first else { return nil }
        return String(base).lowercased()
    }

    /// Builds the `mode=sdk` chat URL, re-injecting the natively-owned session
    /// (`_lsuid` / `_lscid`) on every load.
    ///
    /// When `fresh` is `true`, `_lscid` is omitted and `fresh=true` is added so
    /// the web runtime starts a new conversation and ignores any prior one
    /// (local cache + server's most-recent). The anon user (`_lsuid`) is kept so
    /// the new conversation still belongs to the same pseudonymous user.
    func chatURL(
        anonUserId: String?,
        conversationId: String?,
        fresh: Bool = false,
        openIntent: String? = nil,
        includeInitialSearch: Bool = true
    ) -> URL {
        var components = URLComponents(
            url: baseURL.appendingPathComponent(agentId),
            resolvingAgainstBaseURL: false
        )!

        var queryItems = [
            URLQueryItem(name: "embedded", value: "true"),
            URLQueryItem(name: "mode", value: "sdk"),
            URLQueryItem(name: "platform", value: "ios"),
            URLQueryItem(name: "isMobile", value: "true"),
            URLQueryItem(name: "hostManagedVisibility", value: "true")
        ]

        if let anonUserId { queryItems.append(URLQueryItem(name: "_lsuid", value: anonUserId)) }
        if fresh {
            queryItems.append(URLQueryItem(name: "fresh", value: "true"))
        } else if let conversationId {
            queryItems.append(URLQueryItem(name: "_lscid", value: conversationId))
        }
        if let openIntent {
            queryItems.append(URLQueryItem(name: "openIntent", value: openIntent))
        }
        if let normalizedLocale {
            queryItems.append(URLQueryItem(name: "locale", value: normalizedLocale))
        }
        if let normalizedWidgetVersion {
            queryItems.append(URLQueryItem(name: "wv", value: normalizedWidgetVersion))
            if let normalizedPreviewToken {
                queryItems.append(URLQueryItem(name: "pt", value: normalizedPreviewToken))
            }
        }
        if let normalizedAgentVersion {
            queryItems.append(URLQueryItem(name: "av", value: normalizedAgentVersion))
        }
        if developmentMode {
            queryItems.append(URLQueryItem(name: "dev", value: "1"))
        }
        if includeInitialSearch, let query = normalizedInitialSearchQuery {
            queryItems.append(URLQueryItem(name: "initialSearch", value: query))
            queryItems.append(URLQueryItem(name: "searchProductsOnly", value: initialSearchProductsOnly ? "true" : "false"))
            queryItems.append(URLQueryItem(name: "suppressWelcome", value: "true"))
        }

        components.queryItems = queryItems
        components.percentEncodedQuery = components.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        return components.url!
    }
}
