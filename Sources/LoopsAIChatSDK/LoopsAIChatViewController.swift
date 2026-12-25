import UIKit
import WebKit
import SafariServices
import LoopsAIAnalytics

open class LoopsAIChatViewController: UIViewController {
    public let config: LoopsAIChatConfig

    /// Natively-owned anonymous session. Exposed so a host can
    /// share one store across multiple chat presentations if desired.
    public let sessionStore: LoopsSessionStore

    public weak var delegate: LoopsAIChatDelegate?

    public var cartHandler: LoopsAICartHandler? {
        didSet {
            let hadHandler = oldValue != nil
            let hasHandler = cartHandler != nil
            guard hadHandler != hasHandler,
                  let engine,
                  engine.presenter === self,
                  engine.isWebReady else { return }
            bridge.sendInitConfig(to: engine.webView, config: config, hasCartHandler: hasHandler)
        }
    }

    /// The presented runtime (WKWebView + bridge + ready state). Borrowed warm
    /// from `LoopsChatWebViewPool` when keep-alive is on, otherwise created cold.
    private var engine: LoopsChatEngine!
    /// True when `engine` was reused warm (already loaded) — skip the cold load.
    private var reusedWarmEngine = false
    private lazy var analyticsDispatcher = config.analytics.makeDispatcher()

    internal var webView: WKWebView? { engine?.webView }
    private var bridge: LoopsAIChatBridge { engine.bridge }
    private var isWebReady: Bool {
        get { engine?.isWebReady ?? false }
        set { engine?.isWebReady = newValue }
    }
    /// One-shot: when set, the next load starts a fresh conversation (skips
    /// `_lscid`, passes `fresh=true`). Seeded from `config.startFresh`.
    private lazy var startFreshOnNextLoad: Bool = config.startFresh
    private var pendingSearch: (query: String, productsOnly: Bool)?
    private var pendingProductQuestion: [String: Any]?
    private var bootstrapInFlight = false
    private var productQuestionNavigationInFlight = false
    private lazy var pendingEntryPoint: String? = config.normalizedEntryPoint
    private var loadedEntryPointInURL = false
    private var hasAppeared = false
    private var reportedWidgetVisible = false
    private var isNotifyingReady = false
    private var contentRevealed = false
    private var dispatchedEntryAction = false
    private var revealFallbackWorkItem: DispatchWorkItem?
    private var pendingLaunchSearch: (query: String, productsOnly: Bool)?
    private var launchSearchNavigationInFlight = false
    internal var sessionBootstrap: ((@escaping () -> Void) -> Void)?
    internal var webViewFactory: ((WKWebViewConfiguration) -> WKWebView)?
    private let activityIndicator = UIActivityIndicatorView(style: .medium)
    private var errorView: UIView?
    private var closeButton: UIButton?
    private var closeButtonDim: UIView?

    public init(
        config: LoopsAIChatConfig,
        delegate: LoopsAIChatDelegate? = nil,
        cartHandler: LoopsAICartHandler? = nil,
        sessionStore: LoopsSessionStore = LoopsSessionStore()
    ) {
        self.config = config
        self.sessionStore = sessionStore
        super.init(nibName: nil, bundle: nil)
        self.delegate = delegate
        self.cartHandler = cartHandler
        pendingProductQuestion = config.productQuestion?
            .bridgePayload(intentId: UUID().uuidString)
        if let query = config.normalizedInitialSearchQuery {
            pendingLaunchSearch = (query, config.initialSearchProductsOnly)
        }
        modalPresentationStyle = .fullScreen
        if let initialContext = config.initialContext {
            feedAnalyticsProductContext(initialContext)
        }
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    open override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground
        setupWebView()
        setupActivityIndicator()
        if config.showCloseButton {
            setupCloseButton()
        }

        if reusedWarmEngine && !config.startFresh && pendingProductQuestion == nil {
            // Warm path: the runtime is already loaded + ready — reattach with no
            // network, no reload, no JS re-execution. Instant reopen.
            resumeWarmEngine()
        } else {
            if reusedWarmEngine {
                // Reused the WebView but the host asked for a fresh conversation:
                // reload in place (warm process + cached assets → still fast).
                isWebReady = false
            }
            bootstrapSessionThenLoad()
        }
    }

    open override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        hasAppeared = true
        reportWidgetVisibleIfReady()
    }

    open override var preferredStatusBarStyle: UIStatusBarStyle { .default }

    /// On rotation / size-class change, tell the web runtime whether the layout is
    /// compact (`mobileStateChange`). Uses the horizontal size class —
    /// the correct iOS signal — rather than a raw width threshold (an iPhone in
    /// landscape is still a compact, "mobile" layout). The initial state is seeded
    /// in the load URL; this keeps the runtime in sync afterwards.
    open override func viewWillTransition(
        to size: CGSize,
        with coordinator: UIViewControllerTransitionCoordinator
    ) {
        super.viewWillTransition(to: size, with: coordinator)
        coordinator.animate(alongsideTransition: nil) { [weak self] _ in
            guard let self else { return }
            self.sendMobileStateChange(isMobile: self.traitCollection.horizontalSizeClass == .compact)
        }
    }

    private func setupWebView() {
        let key = config.webCacheKey

        // Reuse a warm, ready engine when keep-alive is on and one is free.
        if config.keepAliveEnabled,
           let warm = LoopsChatWebViewPool.shared.borrowWarmEngine(forKey: key) {
            engine = warm
            reusedWarmEngine = true
        } else {
            engine = makeEngine()
            if config.keepAliveEnabled {
                LoopsChatWebViewPool.shared.store(engine, forKey: key)
            }
        }

        let wv = engine.webView
        // (Re)point the bridge + web delegates at THIS controller. A warm engine
        // still references the previously-presented (now-dismissed) controller, so
        // this re-wiring must happen on every presentation, warm or cold.
        if let host = config.baseHost { bridge.allowedHosts.insert(host) }
        engine.presenter = self
        wv.navigationDelegate = self
        wv.uiDelegate = self

        // A warm WebView may still be parented in the dismissed controller's view.
        wv.removeFromSuperview()
        wv.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(wv)

        NSLayoutConstraint.activate([
            wv.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
            wv.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            wv.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            wv.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor)
        ])
    }

    /// Build a cold engine: a fresh bridge + a `WKWebView` on the persistent data
    /// store, so the HTTP cache / cookies / localStorage are shared and survive
    /// across opens even when keep-alive is disabled.
    private func makeEngine() -> LoopsChatEngine {
        let newBridge = LoopsAIChatBridge()
        let configuration = LoopsChatWebViewPool.shared.makeConfiguration()
        configuration.userContentController.add(newBridge, name: LoopsAIChatBridge.handlerName)

        let wv = webViewFactory?(configuration) ?? WKWebView(frame: .zero, configuration: configuration)
        wv.scrollView.contentInsetAdjustmentBehavior = .never
        wv.scrollView.bounces = false
        wv.isOpaque = false
        wv.backgroundColor = .systemBackground
        wv.alpha = 0

        if #available(iOS 16.4, *) {
            #if DEBUG
            wv.isInspectable = true
            #else
            wv.isInspectable = false
            #endif
        }

        let engine = LoopsChatEngine(
            webView: wv,
            bridge: newBridge,
            config: config,
            sessionStore: sessionStore,
            analyticsDispatcher: analyticsDispatcher
        )
        newBridge.engine = engine
        return engine
    }

    /// Reattach a still-loaded, already-ready runtime. No network, no reload — show
    /// it immediately and re-fire readiness so the host re-applies context and runs
    /// its entry-point intent (suggestSize / VTO / search) on the warm WebView.
    private func resumeWarmEngine() {
        activityIndicator.stopAnimating()
        // borrowWarmEngine only hands out ready engines, so `isWebReady` is true.
        if let webView {
            bridge.sendInitConfig(to: webView, config: config, hasCartHandler: cartHandler != nil)
        }
        if let launchSearch = pendingLaunchSearch, let webView {
            pendingLaunchSearch = nil
            launchSearchNavigationInFlight = false
            dispatchedEntryAction = true
            bridge.send(
                .searchEscalation,
                payload: ["query": launchSearch.query, "isOnlySearchProducts": launchSearch.productsOnly],
                to: webView
            )
        }
        engineDidBecomeReady()
    }


    private func setupActivityIndicator() {
        activityIndicator.hidesWhenStopped = true
        activityIndicator.color = .secondaryLabel
        activityIndicator.translatesAutoresizingMaskIntoConstraints = false
        activityIndicator.accessibilityLabel = "Loading chat"
        view.addSubview(activityIndicator)

        NSLayoutConstraint.activate([
            activityIndicator.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            activityIndicator.centerYAnchor.constraint(equalTo: view.centerYAnchor)
        ])

        activityIndicator.startAnimating()
    }

    private func setupCloseButton() {
        let button = UIButton(type: .system)
        button.translatesAutoresizingMaskIntoConstraints = false

        let symbolConfig = UIImage.SymbolConfiguration(pointSize: 14, weight: .semibold)
        let xImage = UIImage(systemName: "xmark", withConfiguration: symbolConfig)
        button.setImage(xImage, for: .normal)
        button.tintColor = .secondaryLabel

        button.backgroundColor = UIColor.secondarySystemBackground
        button.layer.cornerRadius = 16
        button.layer.masksToBounds = true

        button.addTarget(self, action: #selector(closeButtonTapped), for: .touchUpInside)
        button.alpha = 0
        button.accessibilityLabel = "Close"
        button.accessibilityHint = "Closes the chat"

        view.addSubview(button)
        closeButton = button

        NSLayoutConstraint.activate([
            button.widthAnchor.constraint(equalToConstant: 32),
            button.heightAnchor.constraint(equalToConstant: 32),
            button.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 12),
            button.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -16)
        ])

        let dim = UIView()
        dim.translatesAutoresizingMaskIntoConstraints = false
        dim.backgroundColor = .black
        dim.layer.cornerRadius = 16
        dim.isUserInteractionEnabled = false
        dim.alpha = 0
        button.addSubview(dim)
        closeButtonDim = dim

        NSLayoutConstraint.activate([
            dim.topAnchor.constraint(equalTo: button.topAnchor),
            dim.leadingAnchor.constraint(equalTo: button.leadingAnchor),
            dim.trailingAnchor.constraint(equalTo: button.trailingAnchor),
            dim.bottomAnchor.constraint(equalTo: button.bottomAnchor)
        ])

        webOverlayStateDidChange(animated: false)
    }

    @objc private func closeButtonTapped() {
        if engine.webOverlayCount > 0 {
            closeOverlays()
        } else {
            delegate?.loopsAIChatDidRequestClose(self)
        }
    }

    func webOverlayStateDidChange(animated: Bool) {
        updateCloseButtonDim(animated: animated)
    }

    private func updateCloseButtonDim(animated: Bool) {
        let dimmed = engine.webOverlayCount > 0
        closeButton?.accessibilityHint = dimmed ? "Closes the open panel" : "Closes the chat"
        let target: CGFloat = dimmed ? 0.4 : 0
        guard closeButtonDim?.alpha != target else { return }
        UIView.animate(withDuration: animated ? 0.2 : 0) {
            self.closeButtonDim?.alpha = target
        }
    }

    // MARK: - Session + load

    /// Resolves the anon session natively, then loads the runtime
    /// with `_lsuid` / `_lscid` injected. Falls back to the cached session (or
    /// none) if bootstrap fails — the web runtime can still self-bootstrap.
    private func bootstrapSessionThenLoad() {
        bootstrapInFlight = true
        if let sessionBootstrap {
            sessionBootstrap { [weak self] in
                guard let self else { return }
                self.bootstrapInFlight = false
                self.loadChat()
            }
            return
        }
        let bootstrapper = LoopsSessionBootstrapper(baseURL: config.baseURL, store: sessionStore)
        bootstrapper.bootstrap(agentId: config.agentId) { [weak self] result in
            DispatchQueue.main.async {
                guard let self else { return }
                self.bootstrapInFlight = false
                if case .failure(let error) = result {
                    self.delegate?.loopsAIChat(self, didFailWith: error)
                }
                self.loadChat()
            }
        }
    }

    private func loadChat() {
        reportedWidgetVisible = false
        removeErrorView()
        activityIndicator.startAnimating()
        // `startFreshOnNextLoad` is one-shot: consume it so a later reload (e.g.
        // retry) resumes normally once the new conversation has been persisted.
        let productQuestionOpen = pendingProductQuestion != nil
        productQuestionNavigationInFlight = productQuestionOpen
        let fresh = startFreshOnNextLoad || productQuestionOpen
        startFreshOnNextLoad = false
        loadedEntryPointInURL = pendingEntryPoint != nil && !productQuestionOpen
        let includeInitialSearch = pendingLaunchSearch != nil && !productQuestionOpen
        launchSearchNavigationInFlight = includeInitialSearch
        let url = config.chatURL(
            anonUserId: sessionStore.anonUserId,
            conversationId: fresh ? nil : sessionStore.conversationId(for: config.agentId),
            fresh: fresh,
            openIntent: productQuestionOpen ? "product_question" : pendingEntryPoint,
            includeInitialSearch: includeInitialSearch
        )
        engine?.loadedURL = url
        webView?.load(URLRequest(url: url))
    }

    // MARK: - Public API (native → web)

    public func updateContext(_ context: LoopsAIChatContext) {
        feedAnalyticsProductContext(context)
        guard let webView, isWebReady else { return }
        bridge.sendUpdateContext(to: webView, context: context)
    }

    public func sendMessage(_ message: String) {
        guard let webView, isWebReady else { return }
        bridge.send(.sendUserMessage, payload: ["message": message], to: webView)
    }

    public func startVirtualTryOn(product: [String: String]) {
        markEntryActionDispatch()
        guard let webView, isWebReady else { return }
        bridge.send(.startVirtualTryOn, payload: ["product": product], to: webView)
    }

    /// Try on the product currently quoted in the conversation.
    public func startTryOnFromQuote() {
        guard let webView, isWebReady else { return }
        bridge.send(.startTryOnFromQuote, to: webView)
    }

    /// Quote a specific product in the conversation (`quoteProduct`):
    /// the runtime shows that product as a card **above the input** — the same
    /// "quoted product" UI the chat uses when referencing a product — so the user
    /// can ask their own question about it. No message is sent; the user types it.
    ///
    /// This is the native equivalent of the web embed's `quoteProduct(...)` and the
    /// "Ask about this product" entry point. Pairs with `clearProductQuote()` (drop
    /// the quote) and `startTryOnFromQuote()` (try on the quoted product).
    /// - Parameter product: product context; **must include `productCode`** (or
    ///   `code`). The runtime resolves the full product by code and renders the card.
    public func quoteProduct(product: [String: String]) {
        markEntryActionDispatch()
        guard let webView, isWebReady else { return }
        bridge.send(.quoteProduct, payload: ["product": product], to: webView)
    }

    public func suggestSize() {
        markEntryActionDispatch()
        guard let webView, isWebReady else { return }
        bridge.send(.suggestSize, to: webView)
    }

    /// Open the chat in AI search mode with a prefilled query
    /// (`searchEscalation`). Defaults to a **product search** — matching the web
    /// embed's `openWithSearch`, which sends `isOnlySearchProducts: true` so the
    /// runtime returns product results rather than treating the query as an
    /// ordinary chat message. Pass `productsOnly: false` to escalate into a
    /// conversational answer instead.
    /// - Parameter productsOnly: `true` (default) for AI product search; `false`
    ///   to escalate the query into the conversation.
    public func openWithSearch(_ query: String, productsOnly: Bool = true) {
        markEntryActionDispatch()
        pendingProductQuestion = nil
        pendingLaunchSearch = nil
        launchSearchNavigationInFlight = false
        pendingEntryPoint = nil
        loadedEntryPointInURL = false
        guard let webView, isWebReady else {
            pendingSearch = (query, productsOnly)
            return
        }
        bridge.send(
            .searchEscalation,
            payload: ["query": query, "isOnlySearchProducts": productsOnly],
            to: webView
        )
    }

    public func askProductQuestion(
        _ question: String,
        product: [String: String],
        source: LoopsProductQuestionSource = .preset
    ) {
        guard let payload = LoopsProductQuestion(
            question: question,
            product: product,
            source: source
        ).bridgePayload(intentId: UUID().uuidString) else { return }
        pendingProductQuestion = payload
        pendingSearch = nil
        pendingLaunchSearch = nil
        launchSearchNavigationInFlight = false
        sessionStore.setConversationId(nil, for: config.agentId)
        guard engine != nil else { return }
        isWebReady = false
        if !bootstrapInFlight { loadChat() }
    }

    /// Sync a known customer into the conversation
    /// (`syncCustomerDetails`). The web runtime looks up the profile for
    /// `customerId` and enriches the session. Use when your app already knows who
    /// the user is (e.g. after login) so chat / size / recs are personalized.
    public func syncCustomerDetails(customerId: String) {
        guard let webView, isWebReady else { return }
        bridge.send(.syncCustomerDetails, payload: ["customerId": customerId], to: webView)
    }

    /// Match the chat typography to your app (`setWebsiteFont`).
    /// - Parameter fontFamily: a CSS `font-family` value the web runtime applies.
    public func setWebsiteFont(_ fontFamily: String) {
        guard let webView, isWebReady else { return }
        bridge.send(.setWebsiteFont, payload: ["fontFamily": fontFamily], to: webView)
    }

    /// Start a brand-new conversation, discarding the resume pointer. Reloads the
    /// runtime with `fresh=true` so no prior conversation — neither the locally
    /// cached one nor the server's most-recent — is restored. The fresh
    /// conversation is persisted back natively once the web runtime reports it
    /// (`persistSession`), so a later relaunch resumes *it*.
    public func startNewConversation() {
        pendingProductQuestion = nil
        pendingLaunchSearch = nil
        launchSearchNavigationInFlight = false
        sessionStore.setConversationId(nil, for: config.agentId)
        LoopsAIAnalytics.invalidateChatSession(agentId: config.agentId)
        startFreshOnNextLoad = true
        isWebReady = false
        loadChat()
    }

    /// Set the analytics consent state from your app's consent management platform
    /// (`setAnalyticsConsent`). The web runtime maps this to its own
    /// consent gate: `granted` lets analytics dispatch, `false` denies it (stops
    /// every adapter, including the always-on Loops sink). Call this whenever the
    /// user updates their consent; it is forward-compatible (older web runtimes
    /// simply ignore the action).
    /// - Parameter granted: `true` to grant analytics consent, `false` to deny it.
    public func setAnalyticsConsent(_ granted: Bool) {
        LoopsAnalyticsCoordinator.shared.setConsent(granted)
        LoopsAIAnalytics.setConsent(granted)
        LoopsChatWebViewPool.shared.broadcastAnalyticsConsent(granted)
        if let webView, isWebReady {
            bridge.send(.setAnalyticsConsent, payload: ["granted": granted], to: webView)
        }
    }

    /// Clear the active product quote in the conversation
    /// (`clearProductQuote`). Pairs with the `didChangeProductQuote` delegate
    /// callback: when your app dismisses its native quote chip, call this so the
    /// web runtime drops the quote too.
    public func clearProductQuote() {
        guard let webView, isWebReady else { return }
        bridge.send(.clearProductQuote, to: webView)
    }

    /// Close any open web overlay — virtual try-on, size input, sidebars, drawers —
    /// without unloading the WebView (`closeOverlays`). Wire this to a
    /// back gesture / dismiss button so a system back closes the overlay first
    /// instead of tearing down the chat.
    public func closeOverlays() {
        guard let webView, isWebReady else { return }
        bridge.send(.closeOverlays, to: webView)
    }

    /// Host-reported `productContext` → the analytics screen context +
    /// session catalog (emits no event; subsequent commerce events carry it).
    private func feedAnalyticsProductContext(_ context: LoopsAIChatContext) {
        guard let product = context.productContext else { return }
        let code = product["productCode"] ?? product["code"] ?? product["product_id"]
        guard let code, !code.isEmpty else { return }
        LoopsAIAnalytics.updateProductContext(
            productCode: code,
            productName: product["name"],
            productPrice: product["price"],
            productCurrency: product["currency"],
            pageType: product["pageType"] ?? product["page_type"],
            agentId: config.agentId
        )
    }

    /// Tell the web runtime the mobile/compact layout state changed
    /// (`mobileStateChange`). Called automatically on rotation / size-class change;
    /// the initial state is still seeded via the load URL.
    private func sendMobileStateChange(isMobile: Bool) {
        guard let webView, isWebReady else { return }
        bridge.send(.mobileStateChange, payload: ["isMobile": isMobile], to: webView)
    }

    private func sendWidgetVisibility(_ visible: Bool) {
        guard let webView, isWebReady, engine?.presenter === self,
              reportedWidgetVisible != visible else { return }
        reportedWidgetVisible = visible
        var payload: [String: Any] = ["visible": visible]
        if visible, let openSource = pendingEntryPoint {
            if !loadedEntryPointInURL {
                payload["openSource"] = openSource
            }
            pendingEntryPoint = nil
            loadedEntryPointInURL = false
        }
        bridge.send(.widgetVisibility, payload: payload, to: webView)
    }

    private func reportWidgetVisibleIfReady() {
        guard hasAppeared, !isNotifyingReady else { return }
        var node: UIViewController? = self
        while let current = node {
            if current.isBeingDismissed || current.isMovingFromParent { return }
            node = current.parent
        }
        sendWidgetVisibility(true)
    }

    // MARK: - Engine callbacks (web → native)

    func engineDidBeginLoading() {
        reportedWidgetVisible = false
    }

    /// The engine reached `ready` (it already pushed config/context). Reveal the
    /// WebView and notify the host. `ready`/`persistSession`/`trackEvent` are now
    /// owned by the engine so they survive while the chat is closed.
    func engineDidBecomeReady() {
        activityIndicator.stopAnimating()
        if launchSearchNavigationInFlight {
            pendingLaunchSearch = nil
            launchSearchNavigationInFlight = false
        }
        var dispatched = false
        if let pending = pendingSearch, let webView {
            pendingSearch = nil
            pendingEntryPoint = nil
            loadedEntryPointInURL = false
            bridge.send(
                .searchEscalation,
                payload: ["query": pending.query, "isOnlySearchProducts": pending.productsOnly],
                to: webView
            )
            dispatched = true
        }
        if let intent = pendingProductQuestion, let webView, !productQuestionNavigationInFlight {
            bridge.send(.sendProductQuestion, payload: intent, to: webView)
        }
        isNotifyingReady = true
        delegate?.loopsAIChatDidBecomeReady(self)
        isNotifyingReady = false
        if dispatchedEntryAction { dispatched = true }
        if dispatched {
            deferRevealAfterEntryAction()
        } else {
            revealContent()
        }
        reportWidgetVisibleIfReady()
    }

    private func revealContent() {
        guard !contentRevealed else { return }
        contentRevealed = true
        revealFallbackWorkItem?.cancel()
        revealFallbackWorkItem = nil
        UIView.animate(withDuration: 0.2) {
            self.webView?.alpha = 1
            self.closeButton?.alpha = 1
        }
    }

    private func markEntryActionDispatch() {
        if isNotifyingReady { dispatchedEntryAction = true }
    }

    private func deferRevealAfterEntryAction() {
        guard let webView else {
            revealContent()
            return
        }
        webView.callAsyncJavaScript(
            "await new Promise(function(r){requestAnimationFrame(function(){requestAnimationFrame(r)})})",
            arguments: [:],
            in: nil,
            in: .page
        ) { [weak self] _ in
            DispatchQueue.main.async {
                self?.revealContent()
            }
        }
        let fallback = DispatchWorkItem { [weak self] in
            guard let self, !self.contentRevealed else { return }
            self.revealContent()
        }
        revealFallbackWorkItem = fallback
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25, execute: fallback)
    }

    public func notifyCartUpdated(_ snapshot: LoopsCartSnapshot) {
        guard let webView, isWebReady else { return }
        bridge.sendCartUpdated(snapshot, to: webView)
    }

    func handleCartRequest(_ request: LoopsCartRequest) {
        guard let handler = cartHandler else {
            if let webView {
                bridge.sendCartResult(
                    .failure(requestId: request.requestId, reason: .notSupported),
                    operation: request.operation,
                    to: webView
                )
            }
            return
        }
        let guardBox = CartReplyGuard()
        handler.loopsAIChat(request) { [weak self] result in
            guard guardBox.claim() else { return }
            DispatchQueue.main.async { [weak self] in
                guard let self, let webView = self.webView else { return }
                self.bridge.sendCartResult(result, operation: request.operation, to: webView)
            }
        }
    }

    func didReceiveProductQuestionStatus(_ payload: [String: Any]) {
        guard !productQuestionNavigationInFlight,
              let intentId = payload["intentId"] as? String,
              intentId == pendingProductQuestion?["intentId"] as? String else { return }
        pendingProductQuestion = nil
    }

    /// The web runtime asked the host to refresh an auth token.
    /// v1 launches are anon-only; with no `authProvider` this is a no-op.
    func handleTokenRefreshRequest(requestId: String?) {
        // Reserved for the optional auth provider.
    }

    // MARK: - Outbound links

    /// Single entry point for links that must leave the chat WebView: foreign-host
    /// navigations, `_blank` / `window.open` requests, and the `openExternalUrl`
    /// bridge action. Routes to the host so a custom `didRequestOpenURL` can take
    /// over native routing; otherwise the delegate default presents the in-app
    /// browser. The URL is forwarded verbatim so the query (e.g. `loops_ref`
    /// Custom Attribution) survives.
    func handleOutboundURL(_ url: URL) {
        delegate?.loopsAIChat(self, didRequestOpenURL: url)
    }

    /// SDK default for outbound links: open in an in-app `SFSafariViewController`
    /// from the top-most presented controller, preserving the exact URL. Non-web
    /// schemes (mailto/tel/custom) fall back to the system opener since
    /// `SFSafariViewController` only supports http/https.
    public func presentInAppBrowser(url: URL) {
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else {
            UIApplication.shared.open(url)
            return
        }
        var presenter: UIViewController = self
        while let presented = presenter.presentedViewController { presenter = presented }
        presenter.present(SFSafariViewController(url: url), animated: true)
    }

    // MARK: - Error UI

    private func showErrorView() {
        guard errorView == nil else { return }

        let container = UIView()
        container.translatesAutoresizingMaskIntoConstraints = false

        let label = UILabel()
        label.text = "Unable to load chat"
        label.textColor = .secondaryLabel
        label.font = .systemFont(ofSize: 15, weight: .medium)

        let button = UIButton(type: .system)
        button.setTitle("Retry", for: .normal)
        button.titleLabel?.font = .systemFont(ofSize: 15, weight: .semibold)
        button.addTarget(self, action: #selector(retryTapped), for: .touchUpInside)

        let stack = UIStackView(arrangedSubviews: [label, button])
        stack.axis = .vertical
        stack.spacing = 12
        stack.alignment = .center
        stack.translatesAutoresizingMaskIntoConstraints = false

        container.addSubview(stack)
        view.addSubview(container)

        NSLayoutConstraint.activate([
            container.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            container.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            container.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
            container.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor),
            stack.centerXAnchor.constraint(equalTo: container.centerXAnchor),
            stack.centerYAnchor.constraint(equalTo: container.centerYAnchor)
        ])

        errorView = container
    }

    private func removeErrorView() {
        errorView?.removeFromSuperview()
        errorView = nil
    }

    @objc func retryTapped() {
        loadChat()
    }

    /// A SwiftUI `UIViewControllerRepresentable` tears its controller down by
    /// removing it from its parent (not by "dismissing" it), so `viewDidDisappear`'s
    /// `isBeingDismissed`/`isMovingFromParent` can both be false. Releasing here on
    /// parent removal guarantees the engine becomes reusable for the next open.
    open override func willMove(toParent parent: UIViewController?) {
        super.willMove(toParent: parent)
        if parent == nil {
            sendWidgetVisibility(false)
            teardownEngine()
        }
    }

    /// When this controller is actually leaving the screen (dismissed or popped —
    /// not merely covered), hand the engine back. With keep-alive on, the runtime
    /// is kept warm in the pool for an instant reopen; otherwise it is disposed.
    /// (The weak `presenter` also auto-clears on dealloc, so reuse never gets stuck
    /// even if neither this nor `willMove` fires.)
    open override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        hasAppeared = false
        sendWidgetVisibility(false)
        var node: UIViewController? = self
        var dismissing = false
        while let current = node {
            if current.isBeingDismissed || current.isMovingFromParent {
                dismissing = true
                break
            }
            node = current.parent
        }
        guard dismissing else { return }
        teardownEngine()
    }

    private func teardownEngine() {
        hasAppeared = false
        contentRevealed = false
        dispatchedEntryAction = false
        revealFallbackWorkItem?.cancel()
        revealFallbackWorkItem = nil
        guard let engine else { return }
        // If a newer presentation already adopted this engine, leave it untouched —
        // detaching its WebView or clearing its presenter would break that one.
        // (Idempotent: a second call after `self.engine = nil` is a no-op.)
        guard engine.presenter == nil || engine.presenter === self else {
            self.engine = nil
            return
        }

        if config.keepAliveEnabled {
            // Keep the runtime warm: detach the view + release the presenter slot so
            // the engine is reusable. The script handler stays registered (pool owns it).
            engine.webView.removeFromSuperview()
            LoopsChatWebViewPool.shared.release(engine)
        } else {
            // Cold mode: this controller solely owns the engine — fully dispose it.
            LoopsChatWebViewPool.shared.untrack(engine)
            engine.webView.stopLoading()
            engine.webView.configuration.userContentController
                .removeScriptMessageHandler(forName: LoopsAIChatBridge.handlerName)
            engine.webView.removeFromSuperview()
        }
        self.engine = nil
    }

    deinit {
        revealFallbackWorkItem?.cancel()
        // Safety net for a cold engine that teardown didn't reach (e.g. dealloc
        // without viewDidDisappear). Warm engines are owned by the pool — leave them.
        if let engine, !config.keepAliveEnabled {
            LoopsChatWebViewPool.shared.untrack(engine)
            engine.webView.configuration.userContentController
                .removeScriptMessageHandler(forName: LoopsAIChatBridge.handlerName)
        }
    }
}

extension LoopsAIChatViewController: WKNavigationDelegate {
    public func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationAction: WKNavigationAction,
        decisionHandler: @escaping (WKNavigationActionPolicy) -> Void
    ) {
        guard let url = navigationAction.request.url else {
            decisionHandler(.cancel)
            return
        }

        if let host = url.host, bridge.allowedHosts.contains(host) {
            decisionHandler(.allow)
            return
        }

        // Foreign link → open outside the WebView.
        handleOutboundURL(url)
        decisionHandler(.cancel)
    }

    public func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        productQuestionNavigationInFlight = false
    }

    public func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        if launchSearchNavigationInFlight {
            pendingLaunchSearch = nil
            launchSearchNavigationInFlight = false
        }
        // Visual readiness only — the bridge-level `ready` action drives init.
        activityIndicator.stopAnimating()
        UIView.animate(withDuration: 0.25) {
            webView.alpha = 1
            self.closeButton?.alpha = 1
        }
    }

    public func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        launchSearchNavigationInFlight = false
        activityIndicator.stopAnimating()
        showErrorView()
        delegate?.loopsAIChat(self, didFailWith: .load(underlying: error.localizedDescription))
    }

    public func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        launchSearchNavigationInFlight = false
        activityIndicator.stopAnimating()
        showErrorView()
        delegate?.loopsAIChat(self, didFailWith: .load(underlying: error.localizedDescription))
    }

    public func webView(
        _ webView: WKWebView,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        completionHandler(.performDefaultHandling, nil)
    }
}

extension LoopsAIChatViewController: WKUIDelegate {
    /// `target="_blank"` / `window.open` navigations never reach `decidePolicyFor`,
    /// so intercept the new-window request here and route it through the same
    /// outbound path, returning nil so no popup WebView is created.
    public func webView(
        _ webView: WKWebView,
        createWebViewWith configuration: WKWebViewConfiguration,
        for navigationAction: WKNavigationAction,
        windowFeatures: WKWindowFeatures
    ) -> WKWebView? {
        if let url = navigationAction.request.url {
            handleOutboundURL(url)
        }
        return nil
    }

    /// Grant media capture only to allowlisted origins. The host app still needs the
    /// matching usage-description key in its Info.plist or iOS denies the prompt.
    @available(iOS 15.0, *)
    public func webView(
        _ webView: WKWebView,
        requestMediaCapturePermissionFor origin: WKSecurityOrigin,
        initiatedByFrame frame: WKFrameInfo,
        type: WKMediaCaptureType,
        decisionHandler: @escaping (WKPermissionDecision) -> Void
    ) {
        let allowed = bridge.allowedHosts.contains(origin.host)
        decisionHandler(allowed ? .grant : .deny)
    }
}
