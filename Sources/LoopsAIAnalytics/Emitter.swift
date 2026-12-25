import Foundation

/// Event production layer — every public `LoopsAIAnalytics.*` call funnels
/// through here.
///
/// Web parity (`core/emitter.ts` + `collectors/page.ts`): required envelope
/// fields are stamped here, session freshness is guaranteed before each emit
/// (`touch()` first — a rotation emits `app_session_start` + a `screen_view`
/// for the current screen ahead of the triggering event, exactly like web's
/// `site_session_start` → `page_view` → event), and the widget identity rides
/// on the envelope when known.
///
/// All mutation happens on a serial queue so event order is preserved.
final class Emitter: @unchecked Sendable {
    private let config: LoopsAIAnalyticsConfig
    private let store: IdentityStore
    private let sessionManager: SessionManager
    private let identityBridge: IdentityBridge
    private let transport: Transporting
    private let consent: Consent
    private let context: AnalyticsContext
    private let queue = DispatchQueue(label: "com.loopsai.analytics.emitter")

    /// `app_ios` for this module — see `AnalyticsEvent.source`.
    static let source = "app_ios"

    /// Consent gate: nothing is produced — and no `visitor_id`/`session` is
    /// persisted — until the owning core reports `started == true`. Set by the
    /// core right after init; defaults permissive so standalone emitter tests
    /// keep working.
    var isEmittingAllowed: () -> Bool = { true }

    /// The current screen's `context` is injected as `screen_context` /
    /// `page_context` on these events.
    private static let commerceContextEvents: Set<String> = [
        "add_to_cart", "remove_from_cart",
        "add_to_wishlist", "remove_from_wishlist",
        "variant_change", "listing_item_click",
    ]

    /// Widget events that mutate the cart without saying add vs remove —
    /// these stamp the `__cart_any__` dedup wildcard.
    private static let widgetCartMutationEvents: Set<String> = [
        "cart_updated", "update_quantity", "quantity_change",
        "cart_item_updated", "update_cart", "cart_change",
    ]

    /// Shared widget-event shaping for the live path and the pre-core buffer:
    /// stream filter → sanitize → `mapped_name` → dedup stamps. `nil` means
    /// drop (denied stream or unsanitizable name).
    static func shapeWidgetEvent(
        name: String,
        mappedName: String?,
        originStream: String?,
        properties: [String: Any]
    ) -> (name: String, properties: [String: Any])? {
        if let stream = originStream,
           stream != "widget", stream != "b2c_ga" { return nil }
        guard let safeName = Sanitizer.sanitizeEventName(name) else { return nil }
        var sanitized = Sanitizer.sanitizeProperties(properties)
        var resolvedMapped: String?
        if let mappedName, mappedName != safeName,
           let safeMapped = Sanitizer.sanitizeEventName(mappedName) {
            sanitized["mapped_name"] = safeMapped
            resolvedMapped = safeMapped
        }
        Dedup.shared.markWidgetItemsFired(name: safeName, properties: sanitized)
        if let resolvedMapped {
            Dedup.shared.markWidgetItemsFired(name: resolvedMapped, properties: sanitized)
        }
        if widgetCartMutationEvents.contains(safeName) ||
           (resolvedMapped != nil && widgetCartMutationEvents.contains(resolvedMapped!)) {
            Dedup.shared.markWidgetCartMutation()
        }
        return (safeName, sanitized)
    }

    /// The current screen, set by `screen(_:path:context:)` — used to re-emit
    /// `screen_view` after a session rotation, as `path` for `screen_exit`,
    /// and as `screen_context`/`page_context` on commerce events.
    private var currentScreen: (
        name: String, path: String, context: AnalyticsScreenContext?, properties: [String: Any]
    )?
    private var screenEnteredAt: TimeInterval?
    /// `updateScreenContext` before the first `screen_view` — parked and merged
    /// into the next screen emit (keeps `pageType`-backed context alive).
    private var pendingScreenContext: AnalyticsScreenContext?
    /// Latest observed navigation path — set at `viewDidAppear`/host `screen`
    /// call time, ahead of the settle delay, so commerce events arriving
    /// during the settle window attribute to the NEW screen, not the old.
    private var latestNavPath: String?
    /// A screen emit suppressed by consent — replayed on the next grant so
    /// the screen's view/context isn't dropped entirely.
    private var blockedScreen: (name: String, path: String, context: AnalyticsScreenContext?, pageType: String?)?

    /// Called at navigation time (before the auto-screen settle window).
    func noteNavigation(path: String) {
        queue.async { [weak self] in self?.latestNavPath = path }
    }

    /// Path for commerce/screen attribution — latest navigation wins over
    /// the last *emitted* screen so a `view_item` during the settle window
    /// binds to the screen the user is actually on.
    var routeAttributionPath: String? {
        queue.sync { latestNavPath ?? currentScreen?.path }
    }

    // MARK: - Cold-start pre-config buffer

    /// True while the remote `zestConfig` decision is pending — events wait in
    /// the in-memory queue (dropped on `enabled: false`/timeout).
    private(set) var pendingRemoteDecision = false
    private var preConfigBuffer: [PendingEmit] = []
    private static let preConfigBufferMax = 50

    enum PendingEmit {
        /// `path == nil` resolves to the current screen path at playback —
        /// the pre-config/pre-core window may precede the first screen emit.
        case track(name: String, path: String?, properties: [String: Any], sanitize: Bool, sourceOverride: String?)
        case screen(name: String, path: String, context: AnalyticsScreenContext?, pageType: String? = nil)
    }

    /// Injectable clock for tests.
    var now: () -> TimeInterval = { Date().timeIntervalSince1970 }

    init(
        config: LoopsAIAnalyticsConfig,
        store: IdentityStore,
        sessionManager: SessionManager,
        identityBridge: IdentityBridge,
        transport: Transporting,
        consent: Consent,
        context: AnalyticsContext
    ) {
        self.config = config
        self.store = store
        self.sessionManager = sessionManager
        self.identityBridge = identityBridge
        self.transport = transport
        self.consent = consent
        self.context = context
    }

    func restoreSession() {
        queue.async { [weak self] in
            guard let self, self.isEmittingAllowed(), !self.consent.isRevoked else { return }
            self.sessionManager.restore()
            if let s = self.blockedScreen {
                self.blockedScreen = nil
                self.emitScreen(name: s.name, path: s.path, context: s.context, pageType: s.pageType)
            }
        }
    }

    // MARK: - Public emit entries (serialized)

    /// `LoopsAIAnalytics.track(name, properties)` — event fired on the current
    /// screen's path. `sanitize: false` is for SDK-built props (typed helpers)
    /// — see `emit` for the web parity rationale.
    func track(_ name: String, path: String?, properties: [String: Any], sanitize: Bool = true) {
        queue.async { [weak self] in
            guard let self else { return }
            if self.pendingRemoteDecision {
                self.bufferPending(.track(name: name, path: path, properties: properties, sanitize: sanitize, sourceOverride: nil))
                return
            }
            self.emit(name, path: path ?? self.currentScreen?.path ?? "/", properties: properties, sanitize: sanitize)
        }
    }

    /// Runs `block` on the emitter queue — used by AutoTracker to serialize a
    /// post-screen decision (e.g. purchase fallback) after `autoScreen`'s
    /// visit-flag reset and before any later emits.
    func performOrdered(_ block: @escaping () -> Void) {
        queue.async { block() }
    }

    /// `LoopsAIAnalytics.screen(name, path, context)` — emits `screen_exit` for
    /// the outgoing screen (if any), then `screen_view`. Screen props are
    /// SDK-built (trusted shape) — they skip the merchant-input sanitizer,
    /// mirroring web `emit` which only `compact`s its own collectors' props.
    func screen(_ name: String, path: String, context: AnalyticsScreenContext?) {
        queue.async { [weak self] in
            guard let self else { return }
            if self.pendingRemoteDecision {
                self.bufferPending(.screen(name: name, path: path, context: context, pageType: nil))
                return
            }
            self.emitScreen(name: name, path: path, context: context, pageType: nil)
        }
    }

    /// `AnalyticsAutoTracker` post-settle auto screen — the `screen` variant
    /// that carries a remote `page_rules`/`page_type` classification.
    func autoScreen(name: String, path: String, pageType: String?, context: AnalyticsScreenContext? = nil) {
        queue.async { [weak self] in
            guard let self else { return }
            if self.pendingRemoteDecision {
                self.bufferPending(.screen(name: name, path: path, context: context, pageType: pageType))
                return
            }
            self.emitScreen(name: name, path: path, context: context, pageType: pageType)
        }
    }

    /// Shared screen transition: exit for the outgoing screen, reset the
    /// visit-scoped dedup flags (a second checkout/purchase on a later screen
    /// is allowed again), then `screen_view`.
    private func emitScreen(name: String, path: String, context: AnalyticsScreenContext?, pageType: String?) {
        // Recording currentScreen/screenEnteredAt before consent would leak
        // that screen's path and active_ms through a later screen_exit once
        // consent is granted, even though screen_view itself was suppressed.
        // The blocked transition is parked — on a later grant it replays as
        // the visible screen so its context isn't silently lost.
        guard isEmittingAllowed(), !consent.isRevoked else {
            blockedScreen = (name, path, context, pageType)
            return
        }
        emitScreenExit()
        Dedup.shared.resetVisitScopedFlags()
        // Always consume the parked context — a screen emitted with an
        // explicit context supersedes it, it must not leak into the next
        // automatic screen.
        let pending = takePendingScreenContext()
        let ctx = context ?? pending
        // No `boundedString` fallback here: that would restore a PII-shaped
        // name (email/phone) that `safeCode` just rejected, and `screen_view`
        // ships with `sanitize: false`.
        let safeScreen = Sanitizer.safeCode(name, max: 80) ?? "screen"
        var props: [String: Any] = ["screen": safeScreen]
        if let pageType { props["page_type"] = pageType }
        if let ctx { props["screen_context"] = ctx.wireObject() }
        currentScreen = (name, path, ctx, props)
        latestNavPath = path
        screenEnteredAt = now()
        emit("screen_view", path: path, properties: props, sanitize: false)
    }

    /// Replays a consent-blocked screen as `screen_view` once emission is
    /// allowed again — the visible screen's view/context isn't lost.
    func emitBlockedScreenIfNeeded() {
        queue.async { [weak self] in
            guard let self, let s = self.blockedScreen,
                  self.isEmittingAllowed(), !self.consent.isRevoked else { return }
            self.blockedScreen = nil
            self.emitScreen(name: s.name, path: s.path, context: s.context, pageType: s.pageType)
        }
    }

    /// App foregrounded — rotate the session if the idle gap expired, then
    /// re-emit `screen_view` for the still-visible screen (web parity: after
    /// idle the first event = session_start → page_view → triggering event).
    func onForeground() {
        queue.async { [weak self] in
            guard let self, self.isEmittingAllowed(), !self.consent.isRevoked else { return }
            self.screenEnteredAt = self.now()
            if self.sessionManager.touch(), let screen = self.currentScreen {
                _ = AutoTracker.shared.takeMaxScrollDepthPct()
                self.emitRaw("app_session_start", path: screen.path, properties: SessionAttribution.shared.consume())
                self.sessionManager.markNotNew()
                self.emitRaw("screen_view", path: screen.path, properties: screen.properties)
            }
        }
    }

    /// App backgrounded — emit `screen_exit` for the visible screen.
    /// `completion` runs after the exit event has reached the transport.
    func onBackground(completion: (() -> Void)? = nil) {
        queue.async { [weak self] in
            self?.emitScreenExit()
            completion?()
        }
    }

    /// The route of the current screen, if any (for `track` without `path`).
    var currentScreenPath: String? {
        queue.sync { currentScreen?.path }
    }

    /// The current screen's structural context — DataLayerCollector
    /// enrichment.
    var currentScreenContext: AnalyticsScreenContext? {
        queue.sync { currentScreen?.context }
    }

    /// Current screen name/path — rules-engine targets.
    var currentScreenInfo: (name: String, path: String)? {
        queue.sync { currentScreen.map { ($0.name, $0.path) } }
    }

    // MARK: - Widget mirror emit (`zestEvent` bridge action)

    /// The widget bridge's `zestEvent` payload: `{v, name, origin_stream,
    /// mapped_name?, properties}`. `b2c_canonical`/`b2c_customer` streams are
    /// dropped to prevent double counting (canonical events already travel
    /// `trackEvent` → `onAnalyticsEvent`).
    func emitWidgetEvent(
        name: String,
        mappedName: String?,
        originStream: String?,
        properties: [String: Any]
    ) {
        queue.async { [weak self] in
            guard let self else { return }
            guard let shaped = Self.shapeWidgetEvent(
                name: name, mappedName: mappedName,
                originStream: originStream, properties: properties
            ) else { return }
            if self.pendingRemoteDecision {
                self.bufferPending(.track(name: shaped.name, path: nil, properties: shaped.properties, sanitize: false, sourceOverride: "widget"))
                return
            }
            self.emit(
                shaped.name,
                path: self.currentScreen?.path ?? "/",
                properties: shaped.properties,
                sanitize: false,
                sourceOverride: "widget"
            )
        }
    }

    /// Time of the last `screen_view` emission — AutoTracker's 150 ms settle.
    var lastScreenEmittedAt: TimeInterval {
        queue.sync { screenEnteredAt ?? 0 }
    }

    // MARK: - Pre-config buffer resolution

    /// Keeps `pendingRemoteDecision` open while the coordinator decides on the
    /// remote config (the cold-start buffer).
    func beginRemoteDecision() {
        queue.sync {
            pendingRemoteDecision = true
            transport.setHeld(true)
        }
    }

    func snapshotPendingState() -> (pending: Bool, entries: [PendingEmit]) {
        queue.sync { (pendingRemoteDecision, preConfigBuffer) }
    }

    func restorePendingState(pending: Bool, entries: [PendingEmit]) {
        queue.sync {
            if pending {
                pendingRemoteDecision = true
                transport.setHeld(true)
            }
            for entry in entries { bufferPending(entry) }
        }
    }

    func clearPendingBuffer() {
        queue.sync { preConfigBuffer.removeAll() }
    }

    /// Facade-level cold-start replay — entries produced before `Core`
    /// existed are emitted in order once the core is started.
    func replay(_ entries: [PendingEmit]) {
        queue.async { [weak self] in
            guard let self else { return }
            for entry in entries {
                if self.pendingRemoteDecision {
                    self.bufferPending(entry)
                    continue
                }
                switch entry {
                case let .track(name, path, properties, sanitize, sourceOverride):
                    self.emit(name, path: path ?? self.currentScreen?.path ?? "/", properties: properties, sanitize: sanitize, sourceOverride: sourceOverride)
                case let .screen(name, path, context, pageType):
                    self.emitScreen(name: name, path: path, context: context, pageType: pageType)
                }
            }
        }
    }

    /// `enabled: true` → buffered events emit in order; `false`/timeout → the
    /// buffer is dropped. The timeout caller decides `reset()`/stop itself.
    func resolveRemoteConfig(enabled: Bool) {
        queue.async { [weak self] in
            guard let self else { return }
            let wasPending = self.pendingRemoteDecision
            self.pendingRemoteDecision = false
            let buffered = self.preConfigBuffer
            self.preConfigBuffer.removeAll()
            guard enabled else { return }
            for entry in buffered {
                switch entry {
                case let .track(name, path, properties, sanitize, sourceOverride):
                    self.emit(name, path: path ?? self.currentScreen?.path ?? "/", properties: properties, sanitize: sanitize, sourceOverride: sourceOverride)
                case let .screen(name, path, context, pageType):
                    self.emitScreen(name: name, path: path, context: context, pageType: pageType)
                }
            }
            if let s = self.blockedScreen {
                self.blockedScreen = nil
                self.emitScreen(name: s.name, path: s.path, context: s.context, pageType: s.pageType)
            }
            guard wasPending else { return }
            self.transport.setHeld(false)
            if self.isEmittingAllowed(), !self.consent.isRevoked { self.transport.flush() }
        }
    }

    /// Queue-internal only — every caller (track/screen/autoScreen/
    /// emitWidgetEvent) already runs on `queue`. A `queue.sync` here would
    /// deadlock against the running task.
    func bufferPending(_ entry: PendingEmit) {
        preConfigBuffer.append(entry)
        if preConfigBuffer.count > Self.preConfigBufferMax {
            preConfigBuffer.removeFirst(preConfigBuffer.count - Self.preConfigBufferMax)
        }
    }

    /// Enriches the current screen with a host-reported product context —
    /// `LoopsAIChatContext.productContext` → `screen_context.detail` (emits no
    /// event; subsequent commerce events carry the context). Before the first
    /// `screen_view` it is parked and merged into the next screen emit.
    func updateScreenContext(_ context: AnalyticsScreenContext) {
        queue.async { [weak self] in
            guard let self else { return }
            if var screen = self.currentScreen {
                screen.context = context
                var props = screen.properties
                props["screen_context"] = context.wireObject()
                screen.properties = props
                self.currentScreen = screen
            } else {
                self.pendingScreenContext = context
            }
        }
    }

    private func takePendingScreenContext() -> AnalyticsScreenContext? {
        let ctx = pendingScreenContext
        pendingScreenContext = nil
        return ctx
    }

    /// Test hook: drain the queue.
    func flushSync() { queue.sync {} }

    // MARK: - Read-only client context (Search API join)

    /// `getClientContext` — refreshes the session like a real emit (idle gap
    /// rotates + fires `app_session_start`/`screen_view`), then returns the
    /// current ids. Never mints a visitor without `started` (the caller gates
    /// on it); a live session exists once started via `restoreSession`.
    func clientContext() -> LoopsAIAnalyticsClientContext? {
        queue.sync {
            guard isEmittingAllowed(), !consent.isRevoked else { return nil }
            let vid = store.peekVisitorId()
            guard let vid, !vid.isEmpty,
                  let sid = sessionManager.peekActiveSessionId(visitorId: vid),
                  !sid.isEmpty
            else { return nil }
            let wid = identityBridge.currentIdentity(agentId: config.agentId)
            return LoopsAIAnalyticsClientContext(id: vid, sessionId: sid, userId: wid?.anonUserId)
        }
    }

    // MARK: - Pipeline (queue-only)

    /// `screen_exit` goes straight to `emitRaw` — NO session touch. Web parity:
    /// `page_exit` rides the beacon path (`emitBeacon`) because rotating the
    /// session for an exit event is meaningless — the exit belongs to the
    /// session that viewed the screen. A `currentScreen` implies a prior
    /// `screen_view`, so the session id is always set here.
    private func emitScreenExit() {
        guard let screen = currentScreen, let enteredAt = screenEnteredAt else { return }
        let activeMs = max(0, Int((now() - enteredAt) * 1000))
        var props: [String: Any] = ["active_ms": activeMs]
        if let pct = AutoTracker.shared.takeMaxScrollDepthPct(), pct > 0 {
            props["scroll_depth_pct"] = min(100, pct)
        }
        emitRaw("screen_exit", path: screen.path, properties: props)
        screenEnteredAt = nil
    }

    /// Session freshness first; rotation emits `app_session_start` (and a
    /// `screen_view` for the current screen on non-screen triggers — web
    /// parity) ahead of the triggering event.
    ///
    /// `sanitize` applies the merchant-input deny-key hygiene (`track` and
    /// other public API input) — SDK-internal props (screen/session/search
    /// helpers) are trusted shapes that only get `compact`, exactly like web
    /// `emit` vs `sanitizeWidgetProperties` in core/sanitizer.ts.
    private func emit(
        _ name: String,
        path: String,
        properties: [String: Any],
        sanitize: Bool = true,
        sourceOverride: String? = nil
    ) {
        guard isEmittingAllowed() else { return }
        let rotated = sessionManager.touch()
        if rotated || sessionManager.isNew {
            // Deep-link UTM attribution rides the session_start (web
            // `extractSessionAttribution` parity).
            emitRaw("app_session_start", path: currentScreen?.path ?? path,
                    properties: SessionAttribution.shared.consume())
            sessionManager.markNotNew()
            if rotated, name != "screen_view", let screen = currentScreen {
                screenEnteredAt = now()
                _ = AutoTracker.shared.takeMaxScrollDepthPct()
                emitRaw("screen_view", path: screen.path, properties: screen.properties)
            }
        }
        emitRaw(name, path: path, properties: properties, sanitize: sanitize, sourceOverride: sourceOverride)
    }

    /// Stamps the envelope and posts — no session checks (the caller owns
    /// ordering). Runs only on `queue`.
    private func emitRaw(
        _ name: String,
        path: String,
        properties: [String: Any],
        sanitize: Bool = false,
        sourceOverride: String? = nil
    ) {
        guard isEmittingAllowed(), !consent.isRevoked,
              let safeName = Sanitizer.sanitizeEventName(name) else { return }

        var enriched = properties

        // transaction_id normalization + dedup: DOM "#1001" and dataLayer
        // "1001" are the same order; an email-shaped id drops the event.
        if safeName == "purchase_completed" {
            // A submitted order must not leak its cart into the next order's
            // `items_inferred` fallback — wipe even when dedup drops this one.
            store.clearRememberedCartItems()
            if let raw = enriched["transaction_id"] as? String {
                guard let tx = Sanitizer.normalizeTransactionId(raw) else { return }
                enriched["transaction_id"] = tx
                if store.markTransactionSeen(tx, now: now()) { return }
            }
        }

        let wid = identityBridge.currentIdentity(agentId: config.agentId)
        let base = sanitize ? Sanitizer.sanitizeProperties(enriched) : enriched
        var compacted = Sanitizer.compact(base) as? [String: Any] ?? [:]

        // Active screen context is attached AFTER the merchant sanitizer so
        // `sanitize: true` host calls keep the SDK-owned enrichment (the
        // deny-key pass would drop dict-valued props).
        if Self.commerceContextEvents.contains(safeName),
           let ctx = currentScreen?.context {
            let wire = ctx.wireObject()
            if compacted["screen_context"] == nil { compacted["screen_context"] = wire }
            if compacted["page_context"] == nil { compacted["page_context"] = wire }
        }

        let budgeted = Sanitizer.enforcePropKeyBudget(compacted)

        let event = AnalyticsEvent(
            eventId: UUID().uuidString.lowercased(),
            name: safeName,
            source: sourceOverride ?? Self.source,
            occurredAt: Self.iso8601(now: now()),
            agentId: config.agentId,
            siteVisitorId: store.visitorId(),
            siteSessionId: sessionManager.currentSessionId,
            path: Sanitizer.sanitizePath(path),
            anonUserId: wid?.anonUserId,
            conversationId: wid?.conversationId,
            context: context,
            properties: budgeted
        )
        transport.post(event.wireObject())
    }

    private static let isoFormatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    static func iso8601(now: TimeInterval) -> String {
        isoFormatter.string(from: Date(timeIntervalSince1970: now))
    }
}
