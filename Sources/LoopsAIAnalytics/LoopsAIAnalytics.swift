import Foundation
import UIKit

/// Loops AI Analytics — the behavioral event collector for native apps.
///
/// The native counterpart of the web host-side collector: same envelope,
/// same `POST {api_base_url}/v1/z/m` single-event wire, same consent gate
/// and session rules.
///
/// Configure once at app start (after the CMP resolves consent); then call
/// ``screen(_:path:context:)`` on screen changes and
/// ``track(_:path:properties:)`` for funnel events. The SDK auto-manages
/// `site_session_id` rotation (30-min idle) and emits `app_session_start` /
/// `screen_exit`.
///
/// ```swift
/// LoopsAIAnalytics.configure(LoopsAIAnalyticsConfig(
///     agentId: "…",
///     apiBaseURL: URL(string: "https://ingest.loopsai.com")!,
///     consentGiven: consent.analytics
/// ))
/// LoopsAIAnalytics.screen("product_detail", path: "/products/42",
///     context: .detail(item: .init(productId: "42")))
/// LoopsAIAnalytics.track("add_to_cart", properties: ["product_id": "42"])
/// ```
public enum LoopsAIAnalytics {

    /// Holds the live pipeline after ``configure(_:)``.
    final class Core: @unchecked Sendable {
        let config: LoopsAIAnalyticsConfig
        let store: IdentityStore
        let sessionManager: SessionManager
        let identityBridge: IdentityBridge
        let transport: Transporting
        let consent = Consent()
        let emitter: Emitter
        let lifecycle: Lifecycle
        private var _remoteRules: AnalyticsCollectorRules?
        private var _remoteCaptureQuery: Bool?
        var started = false
        let lock = NSLock()

        /// Runtime rules applied once the remote `zestConfig`
        /// (`/api/widget-config/{agentId}?platform=ios`) arrives. Locked like
        /// `started` — `DataLayerCollector`/`AutoTracker` read these from
        /// Firebase/main/work queues while the coordinator queue writes them.
        var remoteRules: AnalyticsCollectorRules? {
            get { lock.lock(); defer { lock.unlock() }; return _remoteRules }
            set { lock.lock(); _remoteRules = newValue; lock.unlock() }
        }
        var remoteCaptureQuery: Bool? {
            get { lock.lock(); defer { lock.unlock() }; return _remoteCaptureQuery }
            set { lock.lock(); _remoteCaptureQuery = newValue; lock.unlock() }
        }

        /// Remote `capture_query` overrides the local flag; otherwise config.
        var effectiveCaptureQuery: Bool {
            lock.lock(); defer { lock.unlock() }
            return _remoteCaptureQuery ?? config.captureQuery
        }

        var isStarted: Bool {
            lock.lock()
            defer { lock.unlock() }
            return started
        }

        init(
            config: LoopsAIAnalyticsConfig,
            store: IdentityStore? = nil,
            identityBridge: IdentityBridge = IdentityBridge(),
            transport: Transporting? = nil
        ) {
            self.config = config
            let resolvedStore = store ?? IdentityStore(agentScope: config.agentId)
            self.store = resolvedStore
            self.sessionManager = SessionManager(store: resolvedStore, idleTimeout: config.idleTimeout)
            self.identityBridge = identityBridge
            let consent = self.consent
            self.transport = transport ?? Transport(apiBaseURL: config.apiBaseURL, agentId: config.agentId) { consent.isRevoked }
            self.emitter = Emitter(
                config: config,
                store: resolvedStore,
                sessionManager: sessionManager,
                identityBridge: identityBridge,
                transport: self.transport,
                consent: consent,
                context: Self.deviceContext()
            )
            let activeTransport = self.transport
            self.lifecycle = Lifecycle(
                onForeground: { [weak emitter, weak activeTransport] in
                    emitter?.onForeground()
                    activeTransport?.flush()
                },
                onBackground: { [weak emitter, weak activeTransport] in
                    emitter?.onBackground { activeTransport?.flush() }
                }
            )
            // Consent gate: nothing emits — and no identity is persisted —
            // until `started == true`.
            emitter.isEmittingAllowed = { [weak self] in self?.isStarted == true }
        }

        /// Idempotent start: session restore + lifecycle hooks + cold-start
        /// `app_session_start` — the first `screen_view` comes from the app.
        func start() {
            lock.lock()
            defer { lock.unlock() }
            guard !started else { return }
            started = true
            // Scroll depth is sampled on every touch regardless of consent;
            // discard any pre-consent high-water-mark so the first granted
            // screen's exit does not carry pre-consent browsing behavior.
            _ = AutoTracker.shared.takeMaxScrollDepthPct()
            emitter.restoreSession()
            lifecycle.install()
            transport.flush()
        }

        /// Replaced by a newer `configure` — releases resources but KEEPS the
        /// persisted identity (the visitor is the same person).
        func shutdown() {
            // Held first: events drained during teardown are persisted, never uploaded.
            transport.setHeld(true)
            emitter.flushSync()
            lock.lock()
            defer { lock.unlock() }
            transport.cancelAll()
            lifecycle.uninstall()
            started = false
        }

        deinit { lifecycle.uninstall() }

        /// Consent revoke → cancel sends, unhook lifecycle, wipe identities.
        /// `started` flips to `false` before the blocking `flushSync()` —
        /// holding `lock` across it would deadlock against a queued event
        /// still draining on the emitter queue, since it reads `isStarted`
        /// (`isEmittingAllowed`) through the very same lock.
        func stop() {
            lock.lock()
            started = false
            consent.markRevoked()
            lock.unlock()
            transport.cancelAll()
            transport.clearPersistedQueue()
            lifecycle.uninstall()
            emitter.flushSync()
            emitter.clearPendingBuffer()
            store.clearAll()
            sessionManager.reset()
            Dedup.shared.reset()
            ProductCatalog.shared.clear()
            SessionAttribution.shared.clear()
        }

        /// Device/app facts attached to every event's `context` field.
        static func deviceContext() -> AnalyticsContext {
            AnalyticsContext(
                appVersion: Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String,
                device: deviceModel(),
                osVersion: UIDevice.current.systemVersion,
                locale: Locale.current.identifier.replacingOccurrences(of: "_", with: "-")
            )
        }

        /// utsname machine id (`iPhone17,2`) — same approach as
        /// `LoopsAnalyticsContext.deviceModel`.
        static func deviceModel() -> String {
            var info = utsname()
            uname(&info)
            let mirror = Mirror(reflecting: info.machine)
            let id = mirror.children.reduce(into: "") { acc, el in
                if let v = el.value as? Int8, v != 0 { acc.append(Character(UnicodeScalar(UInt8(v)))) }
            }
            return id.isEmpty ? UIDevice.current.model : id
        }
    }

    /// Module-internal access — collectors and the auto-tracker reach the
    /// live pipeline here. Written under `coreLock`; reads on host threads
    /// go through `coreSnapshot`.
    static var core: Core?
    private static let coreLock = NSLock()

    /// Lock-protected core snapshot — Firebase/dispatcher ingestion can run
    /// on arbitrary host threads while `configure`/`setConsent`/
    /// `resolveRemoteConfig` replace or clear the core concurrently.
    static var coreSnapshot: Core? {
        coreLock.lock()
        defer { coreLock.unlock() }
        return core
    }

    // MARK: - Cold-start pre-core buffer

    /// Events produced before `Core` exists (the first-launch window where
    /// the coordinator hasn't fetched `zestConfig` yet) wait in memory —
    /// max 50, replayed into the first started core. Dropped once the remote
    /// decision resolves `enabled: false`.
    private static var preCoreBuffer: [Emitter.PendingEmit] = []
    private static let preCoreBufferMax = 50
    private static var remoteDisabled = false
    private static var pendingRemoteDecisionFlag = false

    /// True while a startup batch has been claimed and not yet finished
    /// enqueuing onto the target core's emitter — live `screen`/`track`
    /// calls wait in `preCoreBuffer` until the batch is in front of them,
    /// so older buffered screen views cannot be replayed after a newer
    /// live screen view.
    private static var replayInProgress = false

    private static func bufferPreCore(_ entry: Emitter.PendingEmit) {
        guard pendingConsent != false else { return }
        preCoreBuffer.append(entry)
        if preCoreBuffer.count > preCoreBufferMax {
            preCoreBuffer.removeFirst(preCoreBuffer.count - preCoreBufferMax)
        }
    }

    static func bufferPreCoreIngest(name: String, payload: [String: Any], path: String?) {
        coreLock.lock()
        let disabled = remoteDisabled
        if !disabled {
            bufferPreCore(.track(name: name, path: path, properties: payload, sanitize: true, sourceOverride: nil))
        }
        coreLock.unlock()
    }

    /// Atomically returns the active core when live ingestion should proceed,
    /// or appends to `preCoreBuffer` under `coreLock` when no core exists yet
    /// or startup replay is still draining.
    static func coreForLiveIngest(name: String, payload: [String: Any], path: String?) -> Core? {
        coreLock.lock()
        defer { coreLock.unlock() }
        if remoteDisabled { return nil }
        guard let c = core, !replayInProgress else {
            bufferPreCore(.track(name: name, path: path, properties: payload, sanitize: true, sourceOverride: nil))
            return nil
        }
        return c
    }

    private static func claimStartupBatch(forAgent agentId: String) -> (AnalyticsScreenContext?, [Emitter.PendingEmit]) {
        let ctx = claimProductContext(forAgent: agentId)
        let buffered = preCoreBuffer
        preCoreBuffer.removeAll()
        replayInProgress = !buffered.isEmpty || ctx != nil
        return (ctx, buffered)
    }

    private static func replayClaimedBatch(
        into target: Core,
        parkedContext: AnalyticsScreenContext?,
        buffered: [Emitter.PendingEmit]
    ) {
        var ctx = parkedContext
        var batch = buffered
        while true {
            if let c = ctx {
                target.emitter.updateScreenContext(c)
                ctx = nil
            }
            for entry in batch {
                if case let .track(name, path, properties, sanitize, sourceOverride) = entry,
                   sanitize, sourceOverride == nil {
                    DataLayerCollector.shared.ingest(
                        name: name, payload: properties, path: path,
                        targetCore: target)
                    continue
                }
                target.emitter.replay([entry])
            }
            coreLock.lock()
            let currentSameCore = (core === target)
            let targetAgent = target.config.agentId
            let moreParked = pendingProductContexts[targetAgent] != nil || pendingProductContexts[""] != nil
            if !currentSameCore || (preCoreBuffer.isEmpty && !moreParked) {
                replayInProgress = false
                coreLock.unlock()
                break
            }
            ctx = claimProductContext(forAgent: targetAgent)
            batch = preCoreBuffer
            preCoreBuffer.removeAll()
            coreLock.unlock()
        }
    }

    // MARK: - Configuration

    /// Configure the collector. Safe to call before consent — set
    /// `consentGiven: false` and nothing is collected or sent until
    /// ``setConsent(_:)`` grants it. Calling again replaces the config.
    public static func configure(_ config: LoopsAIAnalyticsConfig) {
        coreLock.lock()
        remoteDisabled = false
        guard Sanitizer.isSafeId(config.agentId) else {
            if config.debug { NSLog("[LoopsAIAnalytics] agentId is required") }
            core?.shutdown()
            core = nil
            replayInProgress = false
            pendingProductContexts.removeAll()
            coreLock.unlock()
            return
        }
        let sameAgent = core?.config.agentId == config.agentId
        if core != nil, !sameAgent {
            preCoreBuffer.removeAll()
        }
        let prevPending = sameAgent ? core?.emitter.snapshotPendingState() : nil
        let prevRules = sameAgent ? core?.remoteRules : nil
        let prevCapture = sameAgent ? core?.remoteCaptureQuery : nil
        let prevBridge = sameAgent ? core?.identityBridge : nil
        let prevSessionIsNew = sameAgent && core?.isStarted == true && core?.sessionManager.isNew == true
        core?.shutdown()
        let c = Core(config: config, identityBridge: prevBridge ?? IdentityBridge())
        if prevSessionIsNew { c.sessionManager.preservePendingSessionStart() }
        c.remoteRules = prevRules
        c.remoteCaptureQuery = prevCapture
        if pendingRemoteDecisionFlag || prevPending?.pending == true {
            c.emitter.restorePendingState(pending: true, entries: prevPending?.entries ?? [])
        } else if let entries = prevPending?.entries, !entries.isEmpty {
            c.emitter.restorePendingState(pending: false, entries: entries)
        }
        core = c
        AutoTracker.shared.autoTrackScreens = config.autoTrackScreens
        AutoTracker.shared.autoTrackTouches = config.autoTrackTouches
        AutoTracker.shared.install()
        let effectiveConsent = pendingConsent ?? config.consentGiven
        var claimed: (AnalyticsScreenContext?, [Emitter.PendingEmit])?
        if effectiveConsent {
            c.start()
            claimed = claimStartupBatch(forAgent: config.agentId)
        }
        coreLock.unlock()
        if let claimed {
            replayClaimedBatch(into: c, parkedContext: claimed.0, buffered: claimed.1)
        }
        if config.debug { NSLog("[LoopsAIAnalytics] configured (consent=\(effectiveConsent))") }
    }

    /// Latest HOST consent verdict (CMP/`setConsent`) — remote consent_mode
    /// decisions never write here, so a previous remote auto-grant cannot
    /// override a later explicit `configure(consentGiven: false)`.
    private static var pendingConsent: Bool?

    public static func setConsent(_ granted: Bool) {
        applyConsentState(granted, hostVerdict: true)
    }

    /// Remote `consent_mode` application — identical effect to `setConsent`
    /// but does not become the sticky host verdict (`pendingConsent`).
    /// `nil` = opt-in required but the host has not answered yet.
    /// For the chat SDK's coordinator — do not call directly.
    public static func applyRemoteConsent(_ granted: Bool?) {
        if granted == nil, awaitHostConsent() { return }
        applyConsentState(granted ?? false, hostVerdict: false)
    }

    /// Keeps an unstarted gate closed without treating silence as a denial: in-memory
    /// signals are dropped, but the disk queue and identity stay for the host's verdict.
    /// Returns `false` when a collector is already running and must be stopped instead.
    private static func awaitHostConsent() -> Bool {
        coreLock.lock()
        defer { coreLock.unlock() }
        guard pendingConsent == nil else { return true }
        if let core, core.isStarted || core.consent.isRevoked { return false }
        preCoreBuffer.removeAll()
        pendingProductContexts.removeAll()
        replayInProgress = false
        core?.emitter.clearPendingBuffer()
        Dedup.shared.reset()
        ProductCatalog.shared.clear()
        SessionAttribution.shared.clear()
        return true
    }

    private static func applyConsentState(_ granted: Bool, hostVerdict: Bool) {
        var toDrain: Core?
        var blocked: Core?
        var claimed: (AnalyticsScreenContext?, [Emitter.PendingEmit])?
        coreLock.lock()
        if !granted {
            preCoreBuffer.removeAll()
            pendingProductContexts.removeAll()
            replayInProgress = false
            if hostVerdict {
                DiskQueue.removeAllPersisted()
            } else if let agentId = core?.config.agentId {
                DiskQueue.removePersisted(agentId: agentId)
            }
        }
        if hostVerdict {
            pendingConsent = granted
        }
        guard let c = core else {
            coreLock.unlock()
            if !granted {
                IdentityStore().clearAll()
                Dedup.shared.reset()
                ProductCatalog.shared.clear()
                SessionAttribution.shared.clear()
            }
            return
        }
        if granted {
            if c.consent.isRevoked {
                let fresh = Core(config: c.config)
                fresh.remoteRules = c.remoteRules
                fresh.remoteCaptureQuery = c.remoteCaptureQuery
                if pendingRemoteDecisionFlag {
                    fresh.emitter.beginRemoteDecision()
                }
                core = fresh
                fresh.start()
                toDrain = fresh
            } else {
                c.start()
                toDrain = c
            }
            blocked = toDrain
            claimed = claimStartupBatch(forAgent: c.config.agentId)
        } else {
            c.stop()
        }
        coreLock.unlock()
        if let toDrain, let claimed {
            replayClaimedBatch(into: toDrain, parkedContext: claimed.0, buffered: claimed.1)
        }
        blocked?.emitter.emitBlockedScreenIfNeeded()
    }

    /// `updateProductContext`/`initContext` productContext arriving before
    /// the first core (or while collection is gated) — parked per agent and
    /// applied when that agent's pipeline starts, so the first chat launch
    /// isn't context-less. The "" key holds untagged host-direct calls.
    private static var pendingProductContexts: [String: AnalyticsScreenContext] = [:]
    private static let pendingProductContextMaxAgents = 8

    private static func parkProductContext(_ ctx: AnalyticsScreenContext, agentId: String?) {
        let key = agentId ?? ""
        if pendingProductContexts[key] == nil &&
            pendingProductContexts.count >= pendingProductContextMaxAgents {
            pendingProductContexts.removeAll(keepingCapacity: false)
        }
        pendingProductContexts[key] = ctx
    }

    private static func claimProductContext(forAgent agentId: String) -> AnalyticsScreenContext? {
        if let scoped = pendingProductContexts.removeValue(forKey: agentId) {
            pendingProductContexts[""] = nil
            return scoped
        }
        return pendingProductContexts.removeValue(forKey: "")
    }

    // MARK: - Tracking

    /// Emit a screen view. Call on every screen change (the app owns its
    /// router — the SDK cannot sniff one). Emits `screen_exit` for the
    /// outgoing screen automatically.
    public static func screen(_ name: String, path: String, context: AnalyticsScreenContext? = nil) {
        coreLock.lock()
        let disabled = remoteDisabled
        if disabled {
            coreLock.unlock()
            return
        }
        guard let c = core, !replayInProgress else {
            bufferPreCore(.screen(name: name, path: path, context: context))
            coreLock.unlock()
            return
        }
        coreLock.unlock()
        c.emitter.screen(name, path: path, context: context)
    }

    public static func track(_ name: String, properties: [String: Any] = [:]) {
        coreLock.lock()
        let disabled = remoteDisabled
        if disabled {
            coreLock.unlock()
            return
        }
        guard let c = core, !replayInProgress else {
            bufferPreCore(.track(name: name, path: nil, properties: properties, sanitize: true, sourceOverride: nil))
            coreLock.unlock()
            return
        }
        coreLock.unlock()
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let stripped = trimmed.hasPrefix("loops_ai_") ? String(trimmed.dropFirst("loops_ai_".count)) : trimmed
        if DataLayerCollector.normalizedEventNames.contains(stripped) {
            DataLayerCollector.shared.ingest(name: trimmed, payload: properties)
            return
        }
        c.emitter.track(name, path: currentPath(c), properties: properties)
    }

    public static func track(_ name: String, path: String, properties: [String: Any] = [:]) {
        coreLock.lock()
        let disabled = remoteDisabled
        if disabled {
            coreLock.unlock()
            return
        }
        guard let c = core, !replayInProgress else {
            bufferPreCore(.track(name: name, path: path, properties: properties, sanitize: true, sourceOverride: nil))
            coreLock.unlock()
            return
        }
        coreLock.unlock()
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let stripped = trimmed.hasPrefix("loops_ai_") ? String(trimmed.dropFirst("loops_ai_".count)) : trimmed
        if DataLayerCollector.normalizedEventNames.contains(stripped) {
            DataLayerCollector.shared.ingest(name: trimmed, payload: properties, path: path)
            return
        }
        c.emitter.track(name, path: path, properties: properties)
    }

    public static func trackPurchase(
        transactionId: String,
        value: Double,
        currency: String,
        items: [AnalyticsLineItem] = []
    ) {
        var props: [String: Any] = [
            "transaction_id": transactionId,
            "value": value,
            "currency": currency,
            "client_observed": true,
        ]
        if !items.isEmpty { props["items"] = items.prefix(20).map { $0.wireObject() } }
        if items.count > 20 { props["items_truncated"] = true }
        coreLock.lock()
        if remoteDisabled {
            coreLock.unlock()
            return
        }
        guard let c = core, !replayInProgress else {
            bufferPreCore(.track(name: "purchase_completed", path: nil, properties: props, sanitize: false, sourceOverride: nil))
            coreLock.unlock()
            return
        }
        coreLock.unlock()
        c.emitter.track("purchase_completed", path: currentPath(c), properties: props, sanitize: false)
    }

    public static func trackSearchSubmit(
        queryLength: Int? = nil,
        resultCount: Int? = nil,
        query: String? = nil,
        searchId: String? = nil,
        responseMs: Int? = nil,
        apiMs: Int? = nil
    ) {
        let qlen = queryLength ?? query?.count
        var props: [String: Any] = [:]
        if let qlen { props["query_length"] = qlen }
        if let resultCount {
            props["result_count"] = resultCount
            if resultCount == 0 { props["zero_results"] = true }
        }
        if let sid = Sanitizer.safeCode(searchId, max: 80) { props["search_id"] = sid }
        if let responseMs, responseMs >= 0 { props["response_ms"] = responseMs }
        if let apiMs, apiMs >= 0 { props["api_ms"] = apiMs }
        coreLock.lock()
        if remoteDisabled {
            coreLock.unlock()
            return
        }
        guard let c = core, !replayInProgress else {
            if pendingConsent != false, !Dedup.shared.wasRecentSearchSubmit(queryLength: qlen) {
                if let qlen { Dedup.shared.markSearchSubmit(queryLength: qlen) }
                bufferPreCore(.track(name: "search_submit", path: nil, properties: props, sanitize: false, sourceOverride: nil))
            }
            coreLock.unlock()
            return
        }
        coreLock.unlock()
        guard !Dedup.shared.wasRecentSearchSubmit(queryLength: qlen) else { return }
        if c.effectiveCaptureQuery, let q = Sanitizer.safeCode(query, max: 100) {
            props["query"] = q
        }
        if let qlen { Dedup.shared.markSearchSubmit(queryLength: qlen) }
        c.emitter.track("search_submit", path: currentPath(c), properties: props, sanitize: false)
    }

    public static func trackSearchResultsUpdate(
        searchId: String? = nil,
        resultCount: Int? = nil,
        trigger: String? = nil,
        responseMs: Int? = nil,
        apiMs: Int? = nil,
        items: [AnalyticsListItem] = []
    ) {
        var props: [String: Any] = [:]
        if let sid = Sanitizer.safeCode(searchId, max: 80) { props["search_id"] = sid }
        if let trig = Sanitizer.safeCode(trigger, max: 40) { props["trigger"] = trig }
        if let resultCount {
            props["result_count"] = resultCount
            if resultCount == 0 { props["zero_results"] = true }
        }
        if let responseMs, responseMs >= 0 { props["response_ms"] = responseMs }
        if let apiMs, apiMs >= 0 { props["api_ms"] = apiMs }
        let wire = items.isEmpty ? [] : items.prefix(20).map { $0.wireObject() }
        if !wire.isEmpty { props["items"] = wire }
        coreLock.lock()
        if remoteDisabled {
            coreLock.unlock()
            return
        }
        guard let c = core, !replayInProgress else {
            if pendingConsent != false, !wire.isEmpty {
                ProductCatalog.shared.remember(properties: ["items": wire])
            }
            bufferPreCore(.track(name: "search_results_update", path: nil, properties: props, sanitize: false, sourceOverride: nil))
            coreLock.unlock()
            return
        }
        coreLock.unlock()
        if !wire.isEmpty, !c.consent.isRevoked {
            ProductCatalog.shared.remember(properties: ["items": wire])
        }
        c.emitter.track("search_results_update", path: currentPath(c), properties: props, sanitize: false)
    }

    public static func trackListingItemClick(
        item: AnalyticsListItem,
        position: Int? = nil,
        searchId: String? = nil
    ) {
        guard let safePid = Sanitizer.safeProductCode(
            item.productMainId ?? item.itemId ?? item.productId, max: 120
        ) else { return }
        var wire = item.wireObject()
        if let position { wire["position"] = position }
        var props: [String: Any] = [
            "product_id": safePid,
            "items": [wire],
        ]
        if let pos = position ?? item.position { props["position"] = pos }
        if let sid = Sanitizer.safeCode(searchId, max: 80) { props["search_id"] = sid }
        coreLock.lock()
        if remoteDisabled {
            coreLock.unlock()
            return
        }
        guard let c = core, !replayInProgress else {
            if pendingConsent != false, !Dedup.shared.consumeWidgetAction(name: "listing_item_click") {
                ProductCatalog.shared.remember(properties: wire)
                bufferPreCore(.track(name: "listing_item_click", path: nil, properties: props, sanitize: false, sourceOverride: nil))
            }
            coreLock.unlock()
            return
        }
        coreLock.unlock()
        guard !Dedup.shared.consumeWidgetAction(name: "listing_item_click") else { return }
        if !c.consent.isRevoked {
            ProductCatalog.shared.remember(properties: wire)
        }
        c.emitter.track("listing_item_click", path: currentPath(c), properties: props, sanitize: false)
    }

    public static func trackLinkClick(url: String) {
        guard let props = DataLayerCollector.classifyLinkURLString(url) else { return }
        coreLock.lock()
        if remoteDisabled {
            coreLock.unlock()
            return
        }
        guard let c = core, !replayInProgress else {
            bufferPreCore(.track(name: "link_click", path: nil, properties: props, sanitize: false, sourceOverride: nil))
            coreLock.unlock()
            return
        }
        coreLock.unlock()
        c.emitter.track("link_click", path: currentPath(c), properties: props, sanitize: false)
    }

    /// Full teardown — consent revoke semantics plus dropping the core;
    /// requires a fresh ``configure(_:)`` to collect again. Primarily a
    /// dev/testing escape hatch; consent flows should use ``setConsent(_:)``.
    public static func reset() {
        coreLock.lock()
        let c = core
        core = nil
        preCoreBuffer.removeAll()
        remoteDisabled = false
        pendingRemoteDecisionFlag = false
        pendingConsent = nil
        pendingProductContexts.removeAll()
        coreLock.unlock()
        c?.stop()
    }

    // MARK: - Client context (Search API join)

    /// Read-only session snapshot for the host's own backend calls (Search
    /// API and friends) so server-side queries join the same analytics
    /// session. Returns `nil` when the collector isn't started, consent was
    /// revoked, or no live session exists — it never mints or rotates a
    /// session, and has no side effects (web `getClientContext` parity).
    public static func getClientContext() -> LoopsAIAnalyticsClientContext? {
        coreLock.lock()
        let c = core
        coreLock.unlock()
        guard let c, c.isStarted else { return nil }
        return c.emitter.clientContext()
    }

    // MARK: - Widget bridge (`zestEvent` action)

    /// Funnel for `LoopsChatEngine.handleAnalyticsEvent(payload)` — the
    /// bridge's `zestEvent` payload (`{v, name, origin_stream, mapped_name,
    /// properties}`). Valid input is forwarded with `source: "widget"` +
    /// device context. For the chat SDK's bridge integration — do not call
    /// directly.
    public static func handleWidgetBridgeEvent(_ payload: [String: Any]) {
        let name = payload["name"] as? String ?? ""
        let properties = payload["properties"] as? [String: Any] ?? [:]
        coreLock.lock()
        let c = core
        let disabled = remoteDisabled
        coreLock.unlock()
        guard !disabled else { return }
        // Item-bearing widget signals feed the session product catalog so
        // the native touch resolver can attribute fallback events — gated on
        // the same permission as emission, or a warm chat (no core yet, or
        // consent just revoked) could repopulate it after a consent wipe.
        let collectingPermitted = c == nil || (c!.isStarted && !c!.consent.isRevoked)
        if collectingPermitted, ["view_item", "view_item_list", "product_card_click",
            "vto_generate_success", "add_to_cart"].contains(name) {
            ProductCatalog.shared.remember(properties: properties)
        }
        if let c {
            c.emitter.emitWidgetEvent(
                name: name,
                mappedName: payload["mapped_name"] as? String,
                originStream: payload["origin_stream"] as? String,
                properties: properties
            )
        } else {
            // Same shaping as `Emitter.emitWidgetEvent` — pre-core entries keep
            // mapped_name, the stream filter, and the dedup stamps.
            guard let shaped = Emitter.shapeWidgetEvent(
                name: name,
                mappedName: payload["mapped_name"] as? String,
                originStream: payload["origin_stream"] as? String,
                properties: properties
            ) else { return }
            coreLock.lock()
            bufferPreCore(.track(name: shaped.name, path: nil, properties: shaped.properties, sanitize: false, sourceOverride: "widget"))
            coreLock.unlock()
        }
    }

    /// Live-conversation identity after `persistSession` — a stale
    /// `conversation_id` is never carried over a cold start; it joins the
    /// envelope from this call on. For the chat SDK's session-store
    /// integration — do not call directly.
    public static func markChatSessionActive(agentId: String, anonUserId: String?, conversationId: String?) {
        coreLock.lock()
        let c = core
        coreLock.unlock()
        c?.identityBridge.markChatSessionActive(
            agentId: agentId,
            anonUserId: anonUserId,
            conversationId: conversationId
        )
    }

    /// New-conversation start — drops the in-memory active entry so a stale
    /// `conversation_id` stops attaching until the next live signal.
    public static func invalidateChatSession(agentId: String) {
        let c = coreLock.withLock { core }
        c?.identityBridge.invalidateActive(agentId: agentId)
    }

    public static func clearChatSessionIdentity() {
        coreLock.lock()
        let c = core
        coreLock.unlock()
        c?.identityBridge.clearOverride()
    }

    // MARK: - Remote config & cold-start buffer

    public static func beginRemoteConfigDecision() {
        coreLock.lock()
        pendingRemoteDecisionFlag = true
        let c = core
        coreLock.unlock()
        c?.emitter.beginRemoteDecision()
    }

    public static var _currentEndpoint: URL? {
        coreLock.lock()
        defer { coreLock.unlock() }
        return core?.config.apiBaseURL
    }

    public static var _currentAgentId: String? {
        coreLock.lock()
        defer { coreLock.unlock() }
        return core?.config.agentId
    }

    public static var _currentIdleTimeout: TimeInterval? {
        coreLock.lock()
        defer { coreLock.unlock() }
        return core?.config.idleTimeout
    }

    public static func resolveRemoteConfig(
        enabled: Bool,
        rules: AnalyticsCollectorRules? = nil,
        captureQuery: Bool? = nil
    ) {
        coreLock.lock()
        pendingRemoteDecisionFlag = false
        let c = core
        if !enabled {
            remoteDisabled = true
            preCoreBuffer.removeAll()
            // Under `coreLock` so a concurrent revoke wipes the disk only after pending writes land.
            core = nil
            c?.emitter.resolveRemoteConfig(enabled: false)
            c?.shutdown()
            coreLock.unlock()
            return
        }
        remoteDisabled = false
        coreLock.unlock()
        guard let c else { return }
        c.remoteRules = rules
        c.remoteCaptureQuery = captureQuery
        c.emitter.resolveRemoteConfig(enabled: true)
    }

    /// Applies remote rules without touching the buffer — used when the
    /// pipeline is reconfigured on a new endpoint mid-flight.
    /// For the coordinator — do not call directly.
    public static func _applyRemoteRules(_ rules: AnalyticsCollectorRules, captureQuery: Bool?) {
        coreLock.lock()
        let c = core
        coreLock.unlock()
        c?.remoteRules = rules
        if let captureQuery { c?.remoteCaptureQuery = captureQuery }
    }

    // MARK: - Deep-link attribution

    /// Captures an inbound deep link's UTM/click-id params; the next
    /// `app_session_start` carries them. Fed automatically from
    /// `UIApplication`/`UIScene` openURL calls when `AutoTracker` is
    /// installed.
    public static func captureDeepLink(_ url: URL) {
        SessionAttribution.shared.captureDeepLink(url)
    }

    /// `initContext`/`updateContext` productContext — enriches the current
    /// screen's `context` with the host-reported product (emits no event;
    /// injected into subsequent commerce events) and remembers the product
    /// in the session catalog.
    public static func updateProductContext(
        productCode: String?,
        productName: String?,
        productPrice: String?,
        productCurrency: String?,
        pageType: String?,
        agentId: String? = nil
    ) {
        coreLock.lock()
        let c = core
        coreLock.unlock()
        guard let code = Sanitizer.safeProductCode(productCode, max: 120), !code.isEmpty else { return }
        var item = AnalyticsDetailItem(productId: code)
        item.name = Sanitizer.boundedString(productName, max: 200)
        item.price = Sanitizer.parseNumber(productPrice)
        item.currency = Sanitizer.normalizeCurrency(productCurrency)
        // Gated like handleWidgetBridgeEvent's catalog write — a host context
        // update right after a consent revoke must not repopulate the
        // catalog that `Core.stop()` just cleared. An agent-tagged context
        // (chat-launched) enriches only its own collector — while another
        // agent's core is running it is parked for its own collector's start.
        let belongsToActive = agentId == nil || c?.config.agentId == agentId
        let collectingPermitted = c == nil || (c!.isStarted && !c!.consent.isRevoked)
        let ctx = AnalyticsScreenContext.detail(item: item)
        if collectingPermitted {
            ProductCatalog.shared.remember(properties: item.wireObject())
            coreLock.lock()
            parkProductContext(ctx, agentId: agentId)
            coreLock.unlock()
        }
        if let c, c.isStarted, !c.consent.isRevoked, belongsToActive {
            c.emitter.updateScreenContext(ctx)
        }
    }

    // MARK: - Widget identity

    /// Manual widget-identity override — wins over the chat SDK's persisted
    /// keys until cleared. Normally unnecessary: the collector reads
    /// `com.loopsai.chat.*` UserDefaults automatically when `LoopsAIChatSDK`
    /// is installed.
    public static func setWidgetIdentity(anonUserId: String, conversationId: String? = nil) {
        coreLock.lock()
        let c = core
        coreLock.unlock()
        c?.identityBridge.setWidgetIdentity(anonUserId: anonUserId, conversationId: conversationId)
    }

    // MARK: - Internals

    private static func currentPath(_ c: Core) -> String {
        c.emitter.currentScreenPath ?? "/"
    }
}
