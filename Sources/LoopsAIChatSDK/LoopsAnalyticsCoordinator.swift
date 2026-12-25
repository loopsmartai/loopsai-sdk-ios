import Foundation
import LoopsAIAnalytics

/// Zero-touch Loops AI Analytics bootstrap for the chat SDK.
///
/// Resolves the collector's endpoint/consent/rules from
/// `GET {baseURL}/api/widget-config/{agentId}?platform=ios` (`zestConfig`
/// node), applying host overrides from `LoopsAnalyticsConfig.loopsAIAnalytics`.
///
/// Endpoint priority: `options.endpoint` → remote `zestConfig.endpoint` →
/// `https://ingest.loopsai.com` (`https://ingest.test.loopsai.com` when the
/// chat base URL is a `*.test.*` host). The chat base URL is never used —
/// `/v1/z/m` is only served on the ingest hosts.
///
/// Cold start: with no cached config the collector is configured immediately
/// (pre-core + pre-config buffers hold up to 50 events) and the remote
/// decision is awaited for 2 s — a timeout resolves `enabled: false`; a later
/// successful fetch re-arms the pipeline.
///
/// Generation guard: every state-changing `ensureStarted`/disable call bumps
/// `generation`. Every piece of async work scheduled from that call (the
/// timeout, the network completion) captures that generation and re-checks it
/// against the live value before touching the shared `LoopsAIAnalytics`
/// singleton. A stale callback from a superseded agent/config is therefore a
/// silent no-op everywhere, instead of each call site needing its own
/// ad hoc "is this still the active agent" guard.
final class LoopsAnalyticsCoordinator: @unchecked Sendable {
    static let shared = LoopsAnalyticsCoordinator()

    private static let prodIngestURL = URL(string: "https://ingest.loopsai.com")!
    private static let testIngestURL = URL(string: "https://ingest.test.loopsai.com")!
    private static let remoteDecisionTimeout: TimeInterval = 2
    private static let cacheKeyPrefix = "com.loopsai.analytics.widgetconfig."

    private var generation = 0
    private var activeAgentId: String?
    /// Fingerprint of the last configuration this coordinator actually
    /// applied for `activeAgentId` — a later `ensureStarted` for the same
    /// agent with *different* host overrides (e.g. an availability probe's
    /// defaults, then the real chat config) must still take effect instead
    /// of being treated as a no-op duplicate attach.
    private var activeSignature: String?
    private var pendingTimeout: DispatchWorkItem?
    /// The last host CMP verdict — later remote `consent_mode` resolution must
    /// not squash a grant/revoke the host already expressed.
    private var hostConsent: Bool?
    private let queue = DispatchQueue(label: "com.loopsai.analytics.coordinator")

    private init() {}

    private static func signature(environment: LoopsEnvironment, options: LoopsAIAnalyticsOptions?) -> String {
        let flags = [
            options?.enabled, options?.consentGiven, options?.captureQuery,
            options?.autoTrackScreens, options?.autoTrackTouches, options?.autoHookFirebase,
        ].map { $0.map(String.init) ?? "" }
        return ([
            environment.baseURL.absoluteString,
            options?.endpoint?.absoluteString ?? "",
        ] + flags).joined(separator: "|")
    }

    func ensureStarted(agentId: String, environment: LoopsEnvironment, analytics: LoopsAnalyticsConfig) {
        let options = analytics.loopsAIAnalytics
        queue.async { [weak self] in
            guard let self else { return }
            guard Self.isSafeId(agentId) else { return }
            if options?.enabled == false {
                if self.activeAgentId == nil || self.activeAgentId == agentId {
                    self.pendingTimeout?.cancel()
                    self.pendingTimeout = nil
                    self.generation += 1
                    self.activeAgentId = nil
                    self.activeSignature = nil
                    LoopsAIAnalytics.resolveRemoteConfig(enabled: false)
                }
                return
            }
            let signature = Self.signature(environment: environment, options: options)
            // True no-op duplicate (e.g. an availability probe re-attach
            // with identical settings, or a chat init racing a cold-start
            // probe for the same agent+config) — an in-flight remote
            // decision for the current generation stays valid either way.
            if self.activeAgentId == agentId && self.activeSignature == signature
                && (LoopsAIAnalytics._currentAgentId == agentId || self.pendingTimeout != nil) {
                return
            }
            self.pendingTimeout?.cancel()
            self.pendingTimeout = nil
            self.generation += 1
            let generation = self.generation
            self.activeAgentId = agentId
            self.activeSignature = signature
            self.start(agentId: agentId, environment: environment, analytics: analytics, generation: generation)
        }
    }

    /// The coordinator's accepted-but-not-yet-live agent — the chat bridge
    /// uses it to admit pre-core widget events whose core hasn't been
    /// configured yet (uncached launch).
    var pendingAgentId: String? {
        queue.sync { activeAgentId }
    }

    func setConsent(_ granted: Bool) {
        // The native gate must be closed before this returns — the async
        // web broadcast would otherwise leave a window where the collector
        // still accepts events after the host revoked.
        queue.sync { hostConsent = granted }
        LoopsAIAnalytics.setConsent(granted)
    }

    /// True while `generation` still matches the coordinator's live value —
    /// the one check every deferred callback below performs before mutating
    /// the shared collector.
    private func isCurrent(_ generation: Int, agentId: String) -> Bool {
        self.generation == generation && self.activeAgentId == agentId
    }

    private func start(
        agentId: String, environment: LoopsEnvironment, analytics: LoopsAnalyticsConfig, generation: Int
    ) {
        let options = analytics.loopsAIAnalytics
        let cached = cachedRemoteConfig(agentId: agentId, environment: environment)
        let initialHookFirebase = options?.autoHookFirebase ?? cached?.autoHookFirebase ?? false
        DataLayerCollector.shared.autoHookFirebase = initialHookFirebase
        AutoTracker.shared.autoTrackScreens = options?.autoTrackScreens ?? cached?.autoTrackScreens ?? true
        AutoTracker.shared.autoTrackTouches = options?.autoTrackTouches ?? cached?.autoTrackTouches ?? false
        AutoTracker.shared.install()
        if initialHookFirebase {
            DataLayerCollector.shared.installFirebaseHookIfPresent()
        }

        if let cached {
            let enabled = options?.enabled ?? cached.enabled
            if !enabled {
                LoopsAIAnalytics.resolveRemoteConfig(enabled: false)
                fetchRemoteConfig(agentId: agentId, environment: environment, analytics: analytics, generation: generation)
                return
            }
            let endpoint = resolveEndpoint(options: options, remote: cached, environment: environment)
            configure(
                agentId: agentId,
                endpoint: endpoint,
                options: options,
                remote: cached,
                analytics: analytics
            )
        } else if options?.enabled == true {
            // Explicit host enable promises not to wait for the remote
            // decision — but it must NOT imply consent: a dashboard set to
            // `explicit_opt_in` keeps the gate closed until the host (or a
            // resolved auto-grant mode in applyRemote) actually grants.
            let endpoint = resolveEndpoint(options: options, remote: nil, environment: environment)
            configure(agentId: agentId, endpoint: endpoint, options: options, remote: nil, analytics: analytics)
            if let verdict = hostConsent ?? options?.consentGiven {
                LoopsAIAnalytics.applyRemoteConsent(verdict)
            }
            LoopsAIAnalytics.resolveRemoteConfig(enabled: true)
        } else {
            LoopsAIAnalytics.beginRemoteConfigDecision()
            scheduleTimeout(agentId: agentId, generation: generation, analytics: analytics)
        }
        fetchRemoteConfig(agentId: agentId, environment: environment, analytics: analytics, generation: generation)
    }

    private func configure(
        agentId: String,
        endpoint: URL,
        options: LoopsAIAnalyticsOptions?,
        remote: AnalyticsCollectorConfig?,
        analytics: LoopsAnalyticsConfig
    ) {
        let consentGiven = consentDecision(options: options, remote: remote)
        // A known policy that removes the grant must stop a running collector, not just swap it for a gated one.
        // Without one the start is provisional: the queue waits for the dashboard's answer.
        if remote != nil, consentGiven == nil, agentId == LoopsAIAnalytics._currentAgentId {
            LoopsAIAnalytics.applyRemoteConsent(nil)
        }
        LoopsAIAnalytics.configure(LoopsAIAnalyticsConfig(
            agentId: agentId,
            apiBaseURL: endpoint,
            consentGiven: consentGiven ?? false,
            idleTimeout: remote?.idleTimeoutMs.map { TimeInterval($0) / 1000 } ?? 30 * 60,
            captureQuery: options?.captureQuery ?? remote?.captureQuery ?? false,
            autoTrackScreens: options?.autoTrackScreens ?? remote?.autoTrackScreens ?? true,
            autoTrackTouches: options?.autoTrackTouches ?? remote?.autoTrackTouches ?? false
        ))
        applyAutoTrackToggles(options: options, remote: remote)
        applyRemoteRules(remote, options: options)
    }

    private static let safeIdRe = try! NSRegularExpression(pattern: #"^[A-Za-z0-9_-]{1,128}$"#)

    private static func isSafeId(_ value: String) -> Bool {
        safeIdRe.firstMatch(in: value, range: NSRange(value.startIndex..., in: value)) != nil
    }

    /// Explicit/cmp consent modes wait for `setAnalyticsConsent`; absent or
    /// `auto_grant` counts as granted (events are still buffered until the
    /// remote decision resolves).
    private static func consentGranted(mode: AnalyticsConsentMode?) -> Bool {
        guard let mode else { return true }
        return mode == .autoGrant
    }

    /// `nil` = opt-in required and nobody has answered yet.
    /// A fetch failure with nothing cached means consent_mode is unknown —
    /// fail closed on consent (not just on `enabled`) rather than assuming
    /// a dashboard that may require explicit opt-in has granted it.
    private func consentDecision(options: LoopsAIAnalyticsOptions?, remote: AnalyticsCollectorConfig?) -> Bool? {
        if let verdict = hostConsent ?? options?.consentGiven { return verdict }
        return remote != nil && Self.consentGranted(mode: remote?.consentMode) ? true : nil
    }

    private func resolveEndpoint(
        options: LoopsAIAnalyticsOptions?,
        remote: AnalyticsCollectorConfig?,
        environment: LoopsEnvironment
    ) -> URL {
        if let endpoint = options?.endpoint { return endpoint }
        if let raw = remote?.endpoint,
           let url = URL(string: raw), url.scheme?.hasPrefix("http") == true { return url }
        let host = environment.baseURL.host ?? ""
        return host.contains(".test.") || host.hasPrefix("test.") || host.hasPrefix("test-")
            ? Self.testIngestURL
            : Self.prodIngestURL
    }

    // MARK: - Remote config fetch

    private func fetchRemoteConfig(
        agentId: String, environment: LoopsEnvironment, analytics: LoopsAnalyticsConfig, generation: Int
    ) {
        let url = environment.baseURL
            .appendingPathComponent("api/widget-config/\(agentId)")
        var comps = URLComponents(url: url, resolvingAgainstBaseURL: false)!
        comps.queryItems = [URLQueryItem(name: "platform", value: "ios")]
        var request = URLRequest(url: comps.url!)
        request.timeoutInterval = 10
        URLSession.shared.dataTask(with: request) { [weak self] data, _, error in
            guard let self else { return }
            var remote: AnalyticsCollectorConfig?
            if error == nil, let data,
               let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let node = json["zestConfig"] as? [String: Any] {
                remote = AnalyticsCollectorConfig.parse(node)
                if remote != nil {
                    self.queue.async {
                        self.cacheRemoteConfig(node, agentId: agentId, environment: environment)
                    }
                }
            }
            self.queue.async {
                guard self.isCurrent(generation, agentId: agentId) else { return }
                self.pendingTimeout?.cancel()
                self.pendingTimeout = nil
                self.applyRemote(remote, agentId: agentId, environment: environment, analytics: analytics)
            }
        }.resume()
    }

    private func scheduleTimeout(agentId: String, generation: Int, analytics: LoopsAnalyticsConfig) {
        var item: DispatchWorkItem!
        item = DispatchWorkItem { [weak self] in
            self?.queue.async {
                // Identity check, not just currency: a fetch that completed
                // between dequeue and execution already cleared
                // `pendingTimeout` — the timeout must not then disable the
                // pipeline the fetch just configured.
                guard let self, self.isCurrent(generation, agentId: agentId),
                      self.pendingTimeout === item else { return }
                self.pendingTimeout = nil
                LoopsAIAnalytics.resolveRemoteConfig(enabled: false)
            }
        }
        pendingTimeout = item
        queue.asyncAfter(deadline: .now() + Self.remoteDecisionTimeout, execute: item)
    }

    /// Remote arrived: apply enabled/consent/endpoint/rules. A `false`
    /// resolution drops the buffered events and shuts the pipeline; when the
    /// endpoint changed the pipeline is reconfigured on the new base URL.
    /// Caller already verified `generation` is still current.
    func applyRemote(
        _ remote: AnalyticsCollectorConfig?,
        agentId: String,
        environment: LoopsEnvironment,
        analytics: LoopsAnalyticsConfig
    ) {
        let options = analytics.loopsAIAnalytics
        let effectiveRemote = remote ?? cachedRemoteConfig(agentId: agentId, environment: environment)
        let enabled = options?.enabled ?? effectiveRemote?.enabled ?? false
        guard enabled else {
            LoopsAIAnalytics.resolveRemoteConfig(enabled: false)
            return
        }
        let endpoint = resolveEndpoint(options: options, remote: effectiveRemote, environment: environment)
        let idleTimeout = effectiveRemote?.idleTimeoutMs.map { TimeInterval($0) / 1000 } ?? 30 * 60
        let consentGiven = consentDecision(options: options, remote: effectiveRemote)

        applyAutoTrackToggles(options: options, remote: effectiveRemote)
        if endpoint != LoopsAIAnalytics._currentEndpoint ||
           agentId != LoopsAIAnalytics._currentAgentId ||
           idleTimeout != LoopsAIAnalytics._currentIdleTimeout {
            configure(
                agentId: agentId,
                endpoint: endpoint,
                options: options,
                remote: effectiveRemote,
                analytics: analytics
            )
            LoopsAIAnalytics.applyRemoteConsent(consentGiven)
        } else {
            LoopsAIAnalytics.applyRemoteConsent(consentGiven)
            applyRemoteRules(effectiveRemote, options: options)
        }
        LoopsAIAnalytics.resolveRemoteConfig(
            enabled: true,
            rules: effectiveRemote.map { AnalyticsCollectorRules(config: $0) },
            captureQuery: options?.captureQuery ?? effectiveRemote?.captureQuery
        )
    }

    /// Auto-track precedence: explicit host override → remote config → on.
    /// Applied outside `configure` as well — a rules-only remote update takes
    /// the no-reconfigure branch but must still honor toggle changes.
    func applyAutoTrackToggles(options: LoopsAIAnalyticsOptions?, remote: AnalyticsCollectorConfig?) {
        let hookFirebase = options?.autoHookFirebase ?? remote?.autoHookFirebase ?? false
        DataLayerCollector.shared.autoHookFirebase = hookFirebase
        AutoTracker.shared.autoTrackScreens = options?.autoTrackScreens ?? remote?.autoTrackScreens ?? true
        AutoTracker.shared.autoTrackTouches = options?.autoTrackTouches ?? remote?.autoTrackTouches ?? false
        if AutoTracker.shared.autoTrackScreens || AutoTracker.shared.autoTrackTouches {
            AutoTracker.shared.install()
        }
        if hookFirebase {
            DataLayerCollector.shared.installFirebaseHookIfPresent()
        }
    }

    private func applyRemoteRules(_ remote: AnalyticsCollectorConfig?, options: LoopsAIAnalyticsOptions?) {
        guard let remote else { return }
        LoopsAIAnalytics._applyRemoteRules(
            AnalyticsCollectorRules(config: remote),
            captureQuery: options?.captureQuery ?? remote.captureQuery
        )
    }

    // MARK: - Cache

    /// Cached as JSON `Data`, not a raw dictionary — `UserDefaults` rejects
    /// `NSNull` (an explicit `"field": null` in the response) as a property
    /// list value and crashes the host app on `set(_:forKey:)`.
    /// Keyed by environment host AND agent — reusing an agent id across
    /// environments must not apply the other environment's cached endpoint/
    /// enabled/consent before the fresh fetch lands.
    private static func cacheKey(agentId: String, environment: LoopsEnvironment) -> String {
        let host = environment.baseURL.host ?? environment.baseURL.absoluteString
        return cacheKeyPrefix + host + "." + agentId
    }

    private func cachedRemoteConfig(agentId: String, environment: LoopsEnvironment) -> AnalyticsCollectorConfig? {
        guard let data = UserDefaults.standard.data(forKey: Self.cacheKey(agentId: agentId, environment: environment)),
              let node = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return nil }
        return AnalyticsCollectorConfig.parse(node)
    }

    private func cacheRemoteConfig(_ node: [String: Any], agentId: String, environment: LoopsEnvironment) {
        guard let data = try? JSONSerialization.data(withJSONObject: node) else { return }
        UserDefaults.standard.set(data, forKey: Self.cacheKey(agentId: agentId, environment: environment))
    }
}
