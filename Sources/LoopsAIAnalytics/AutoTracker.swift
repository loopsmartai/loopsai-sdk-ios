import Foundation
import UIKit
import ObjectiveC

/// Native DOM-collector counterpart — best-effort port of web
/// `collectors/page.ts` + the touch/click resolver.
///
/// 1. `UIViewController.viewDidAppear` swizzle → when the app or
///    `DataLayerCollector` didn't emit a rich `screen` within the 150 ms
///    settle window, an automatic `screen_view` is produced (`page_type`
///    resolved as remote `page_rules` → builtin classifier).
/// 2. `UIWindow.sendEvent` `.ended` touch-up → TR/EN e-commerce button
///    patterns + remote `event_triggers` run over the hit-test hierarchy;
///    when the same action doesn't arrive via the data-layer/widget channel
///    inside 300 ms, a fallback event is emitted (`markDomFire` prevents
///    double counting).
/// 3. Order confirmation — `confirm_*` rules + remembered cart emit
///    `purchase_completed` (`markDomPurchase` 30-min TTL).
public final class AutoTracker: @unchecked Sendable {
    public static let shared = AutoTracker()

    public var autoTrackScreens = true
    public var autoTrackTouches = false

    /// Timestamp of the last automatic `screen_view` — settle evaluation.
    private(set) var lastAutoScreenAt: TimeInterval = 0
    private let workQueue = DispatchQueue(label: "com.loopsai.analytics.autotrack")
    private let scrollLock = NSLock()
    private var maxScrollDepthPct: Int?

    private init() {}

    func takeMaxScrollDepthPct() -> Int? {
        scrollLock.lock()
        defer { scrollLock.unlock() }
        let val = maxScrollDepthPct
        maxScrollDepthPct = nil
        return val
    }

    func recordScrollDepthPct(_ pct: Int) {
        guard pct > 0 else { return }
        let clamped = min(100, pct)
        scrollLock.lock()
        maxScrollDepthPct = max(maxScrollDepthPct ?? 0, clamped)
        scrollLock.unlock()
    }

    // MARK: - Install

    private static var didInstallScreens = false
    private static var didInstallTouches = false
    private static var didInstallDeepLinks = false

    public func install() {
        DispatchQueue.main.async {
            if self.autoTrackScreens && !Self.didInstallScreens {
                Self.didInstallScreens = true
                self.swizzleViewController()
            }
            if self.autoTrackTouches && !Self.didInstallTouches {
                Self.didInstallTouches = true
                self.swizzleWindowSendEvent()
            }
            if !Self.didInstallDeepLinks {
                Self.didInstallDeepLinks = true
                self.swizzleApplicationOpen()
            }
        }
    }

    // MARK: - 1) UIViewController lifecycle

    private func swizzleViewController() {
        Self.swizzle(UIViewController.self,
                     #selector(UIViewController.viewDidAppear(_:)),
                     #selector(UIViewController.loopsai_viewDidAppear(_:)))
    }

    func controllerDidAppear(_ vc: UIViewController) {
        guard autoTrackScreens else { return }
        let appearedAt = Date().timeIntervalSince1970
        let info = Self.screenInfo(for: vc)
        guard info.isMeaningful else { return }
        let headingTexts = Self.headingTexts(in: vc)
        let extractedTotal = Self.totalAmount(in: vc)
        let dom = Self.domSnapshot(in: vc)
        // Route attribution moves with the navigation immediately — a
        // `view_item` ingested during the settle window belongs to the new
        // screen, not the outgoing one.
        let appearedAgentId = LoopsAIAnalytics.coreSnapshot?.config.agentId
        LoopsAIAnalytics.coreSnapshot?.emitter.noteNavigation(path: info.path)

        workQueue.asyncAfter(deadline: .now() + 0.150) { [weak self] in
            guard let self, self.autoTrackScreens else { return }
            guard let core = LoopsAIAnalytics.coreSnapshot else {
                LoopsAIAnalytics.screen(info.name, path: info.path)
                return
            }
            if let appearedAgentId, core.config.agentId != appearedAgentId {
                return
            }
            if !core.isStarted {
                if !core.consent.isRevoked {
                    core.emitter.autoScreen(
                        name: info.name,
                        path: info.path,
                        pageType: Self.builtinPageType(path: info.path, name: info.name)
                    )
                }
                return
            }
            guard !core.consent.isRevoked else { return }

            let rules = core.remoteRules
            let deepLink = SessionAttribution.shared.lastDeepLinkURL.flatMap { URL(string: $0) }
            let orderNo = Self.orderNumber(in: headingTexts)
            let isConfirmScreen = rules.map {
                RulesEngine(rules: $0).isOrderConfirmation(path: info.path, headingTexts: headingTexts)
            } == true

            // Settle: an app/data-layer screen within the window wins.
            if core.emitter.lastScreenEmittedAt <= appearedAt {
                var pageType: String?
                if let rules {
                    pageType = RulesEngine(rules: rules).matchPageType(
                        path: info.path,
                        deepLinkURL: deepLink,
                        classNames: dom.classNames + [info.className],
                        identifiers: dom.identifiers + (info.identifier.map { [$0] } ?? [])
                    )
                }
                if pageType == nil {
                    pageType = Self.builtinPageType(path: info.path, name: info.name)
                }
                self.lastAutoScreenAt = Date().timeIntervalSince1970
                core.emitter.autoScreen(name: info.name, path: info.path, pageType: pageType)
            }

            // Order-confirmation fallback — serialized on the emitter queue
            // AFTER `autoScreen`'s emitScreen (visit-flag reset + screen_view
            // ordering), so the dedup decision can't race the transition and
            // a host purchase that landed in between still wins.
            if isConfirmScreen {
                core.emitter.performOrdered {
                    guard !Dedup.shared.wasPurchaseEmittedThisVisit(),
                          !core.store.wasRecentDomPurchase(
                            path: info.path, orderNo: orderNo, now: appearedAt)
                    else { return }
                    core.store.markDomPurchase(path: info.path, orderNo: orderNo, now: appearedAt)
                    Dedup.shared.markDomPurchaseEmitted()
                    var props: [String: Any] = [
                        "client_observed": true,
                        "dom_observed": true,
                    ]
                    let remembered = core.store.rememberedCartItems()
                    if !remembered.isEmpty {
                        props["items"] = remembered
                        props["items_inferred"] = true
                    }
                    if let orderNo {
                        props["transaction_id"] = orderNo
                    }
                    if let total = extractedTotal {
                        props["value"] = total.value
                        if let currency = total.currency { props["currency"] = currency }
                    }
                    if let rules {
                        let extracted = RulesEngine(rules: rules).extractFields(
                            path: info.path, deepLinkURL: deepLink,
                            datalayerEvent: ["__dom_ids": dom.idText, "__dom_classes": dom.classText])
                        if props["transaction_id"] == nil,
                           let rawTx = extracted["transaction_id"] ?? extracted["purchase.transaction_id"],
                           let tx = Sanitizer.normalizeTransactionId(rawTx) {
                            props["transaction_id"] = tx
                        }
                        if props["value"] == nil,
                           let rawVal = extracted["value"] ?? extracted["purchase.value"],
                           let v = Sanitizer.parseNumber(rawVal) {
                            props["value"] = v
                        }
                    }
                    core.emitter.track("purchase_completed", path: info.path,
                                       properties: props, sanitize: false)
                }
            }
        }
    }

    /// Bounded native hierarchy snapshot — `dom_*` page rules and field
    /// extractors resolve against visible class names, accessibility
    /// identifiers and their texts (the native DOM analog).
    private static func domSnapshot(in vc: UIViewController)
        -> (classNames: [String], identifiers: [String], idText: [String: String], classText: [String: String])
    {
        var classNames: [String] = []
        var identifiers: [String] = []
        var idText: [String: String] = [:]
        var classText: [String: String] = [:]
        func walk(_ view: UIView, depth: Int) {
            guard depth < 7, identifiers.count < 40 else { return }
            let cls = String(describing: type(of: view))
            classNames.append(cls)
            let text = (view as? UILabel)?.text
                ?? (view as? UIButton)?.currentTitle
                ?? view.accessibilityLabel
            if let id = view.accessibilityIdentifier, !id.isEmpty {
                identifiers.append(id)
                if let text, !text.isEmpty { idText[id] = idText[id] ?? String(text.prefix(200)) }
            }
            if let text, !text.isEmpty { classText[cls] = classText[cls] ?? String(text.prefix(200)) }
            for sub in view.subviews { walk(sub, depth: depth + 1) }
        }
        if let root = vc.viewIfLoaded { walk(root, depth: 0) }
        return (classNames, identifiers, idText, classText)
    }

    private struct ScreenInfo {
        let name: String
        let path: String
        let className: String
        let identifier: String?
        let isMeaningful: Bool
    }

    private static func isSkippedController(_ vc: UIViewController, className cls: String) -> Bool {
        if cls.hasPrefix("_") { return true }
        let containers = [
            "UINavigationController", "UITabBarController", "UISplitViewController",
            "UIPageViewController", "UIAlertController", "UIInputWindowController",
            "SFSafariViewController", "LoopsAIChatViewController",
        ]
        var cursor: AnyClass? = type(of: vc)
        while let current = cursor {
            let name = String(describing: current)
            if containers.contains(where: { name.contains($0) }) { return true }
            cursor = class_getSuperclass(current)
        }
        return false
    }

    /// Leaf/meaningful screen filter — container classes and chat/builtin
    /// wrappers are skipped; untitled generic hosting controllers aren't
    /// tracked.
    private static func screenInfo(for vc: UIViewController) -> ScreenInfo {
        let cls = String(describing: type(of: vc))
        if isSkippedController(vc, className: cls) {
            return ScreenInfo(name: cls, path: "/", className: cls, identifier: nil, isMeaningful: false)
        }

        let title = vc.title ?? vc.navigationItem.title
        let identifier = vc.viewIfLoaded?.accessibilityIdentifier
        let isHosting = cls.contains("UIHostingController") || cls.contains("HostingController")
        let meaningfulName: String? = title ?? identifier ?? (isHosting ? Self.hostingTitle(in: vc) : cls)
        guard let name = meaningfulName, !name.isEmpty else {
            return ScreenInfo(name: cls, path: "/", className: cls, identifier: identifier, isMeaningful: false)
        }
        // Slugging destroys the `@`/digit-run shape sanitizePath looks for —
        // "buyer@example.com" would otherwise become the unredacted path
        // segment "buyer-example-com". Reject PII-shaped titles up front.
        let path = Sanitizer.safeCode(name, max: 200) != nil ? "/" + slug(name) : "/screen"
        return ScreenInfo(
            name: name,
            path: path,
            className: cls,
            identifier: identifier,
            isMeaningful: true
        )
    }

    /// SwiftUI root — the visible header label is a better screen name than
    /// the generic hosting-controller class.
    private static func hostingTitle(in vc: UIViewController) -> String? {
        headingTexts(in: vc).first
    }

    /// Visible heading texts — the first few large `UILabel`s + header-trait
    /// accessibility nodes (for `confirm_heading_contains` + negative guard).
    private static func headingTexts(in vc: UIViewController) -> [String] {
        var out: [String] = []
        func walk(_ view: UIView, depth: Int) {
            guard out.count < 12, depth < 6 else { return }
            if let label = view as? UILabel, let text = label.text,
               label.font.pointSize >= 17 || view.accessibilityTraits.contains(.header) {
                out.append(text)
            } else if view.accessibilityTraits.contains(.header),
                      let text = view.accessibilityLabel {
                out.append(text)
            }
            for sub in view.subviews { walk(sub, depth: depth + 1) }
        }
        if let root = vc.viewIfLoaded { walk(root, depth: 0) }
        return out
    }

    // MARK: - Order-confirmation extraction (web order-confirmation.ts parity)

    private static let orderNoRe = try? NSRegularExpression(
        pattern: #"(?:(?:sipari[şs]\s*(?:no|numaras[ıi]|kodu|#)|order\s*(?:no|number|id|#)|#)\s*[:#-]?\s*([A-Za-z0-9-]{4,40})|(?:sipari[şs]|order|numara)\s*[:#-]?\s*(?=[A-Za-z0-9-]*\d)([A-Za-z0-9-]{4,40}))"#,
        options: .caseInsensitive)

    private static let grandTotalRe = try? NSRegularExpression(
        pattern: #"(?:genel\s*toplam|ödenecek\s*tutar|grand\s*total|order\s*total)\s*[:.]?\s*(TL|₺|TRY|\$|USD|€|EUR|£|GBP)?\s*([0-9][0-9.,\s]{0,15})\s*(TL|₺|TRY|\$|USD|€|EUR|£|GBP)?"#,
        options: .caseInsensitive)

    private static let totalRe = try? NSRegularExpression(
        pattern: #"(?:toplam|total|amount)\s*[:.]?\s*(TL|₺|TRY|\$|USD|€|EUR|£|GBP)?\s*([0-9][0-9.,\s]{0,15})\s*(TL|₺|TRY|\$|USD|€|EUR|£|GBP)?"#,
        options: .caseInsensitive)

    private static let subtotalExcludeRe = try? NSRegularExpression(
        pattern: #"sub\s*-?\s*total|ara\s*toplam|tax|vergi|kdv|shipping|kargo|teslimat|discount|indirim"#,
        options: .caseInsensitive)

    private static let currencyMap: [String: String] = [
        "₺": "TRY", "tl": "TRY", "try": "TRY",
        "$": "USD", "usd": "USD",
        "€": "EUR", "eur": "EUR",
        "£": "GBP", "gbp": "GBP",
    ]

    private static func orderNumber(in headings: [String]) -> String? {
        for text in headings {
            guard let re = orderNoRe,
                  let m = re.firstMatch(in: text, range: NSRange(text.startIndex..., in: text))
            else { continue }
            let r1 = m.range(at: 1)
            let r2 = m.range(at: 2)
            let activeRange = r1.location != NSNotFound ? r1 : r2
            guard let range = Range(activeRange, in: text) else { continue }
            let raw = String(text[range])
            let lower = raw.lowercased()
            if ["confirmed", "received", "completed", "success", "alindi", "alındı", "tamamlandi", "tamamlandı"].contains(lower) {
                continue
            }
            if let tx = Sanitizer.normalizeTransactionId(raw) { return tx }
        }
        return nil
    }

    private static func totalAmount(in vc: UIViewController) -> (value: Double, currency: String?)? {
        var texts: [String] = []
        func walk(_ view: UIView, depth: Int) {
            guard texts.count < 40, depth < 8 else { return }
            if let label = view as? UILabel, let text = label.text, !text.isEmpty {
                texts.append(text)
            }
            for sub in view.subviews { walk(sub, depth: depth + 1) }
        }
        if let root = vc.viewIfLoaded { walk(root, depth: 0) }
        var specificMatch: (value: Double, currency: String?)?
        var fallbackMatch: (value: Double, currency: String?)?
        for text in texts {
            let fullRange = NSRange(text.startIndex..., in: text)
            if let re = grandTotalRe,
               let m = re.firstMatch(in: text, range: fullRange),
               let valueRange = Range(m.range(at: 2), in: text),
               let value = Sanitizer.parseNumber(String(text[valueRange])) {
                let rawCur = Range(m.range(at: 1), in: text).map { String(text[$0]) }
                    ?? Range(m.range(at: 3), in: text).map { String(text[$0]) }
                let currency = rawCur.flatMap { currencyMap[$0.lowercased()] }
                specificMatch = (value, currency)
                continue
            }
            if subtotalExcludeRe?.firstMatch(in: text, range: fullRange) != nil { continue }
            guard let re = totalRe,
                  let m = re.firstMatch(in: text, range: fullRange),
                  let valueRange = Range(m.range(at: 2), in: text),
                  let value = Sanitizer.parseNumber(String(text[valueRange])) else { continue }
            let rawCur = Range(m.range(at: 1), in: text).map { String(text[$0]) }
                ?? Range(m.range(at: 3), in: text).map { String(text[$0]) }
            let currency = rawCur.flatMap { currencyMap[$0.lowercased()] }
            fallbackMatch = (value, currency)
        }
        return specificMatch ?? fallbackMatch
    }

    // MARK: - Builtin page classifier

    /// Fallback `page_type` when no remote rule matches — TR/EN route +
    /// screen-name vocabulary (home, listing, detail, cart, checkout, search).
    private static let builtinPagePatterns: [(pattern: String, type: String)] = [
        (#"checkout|odeme|ödeme|siparis|sipariş"#, "checkout"),
        (#"cart|sepet|basket"#, "cart"),
        (#"search|arama"#, "search"),
        (#"detail|urun|ürün|product|item|pdp"#, "detail"),
        (#"list|category|kategori|catalog|katalog|collection|koleksiyon"#, "listing"),
        (#"home|anasayfa|main|root"#, "home"),
    ]

    static func builtinPageType(path: String, name: String) -> String? {
        let hay = (path + " " + name).lowercased()
        for (pattern, type) in builtinPagePatterns {
            if hay.range(of: pattern, options: .regularExpression) != nil { return type }
        }
        return nil
    }

    // MARK: - 2) UIWindow touch resolver

    private func swizzleWindowSendEvent() {
        Self.swizzle(UIWindow.self,
                     #selector(UIWindow.sendEvent(_:)),
                     #selector(UIWindow.loopsai_sendEvent(_:)))
    }

    /// TR/EN builtin e-commerce button patterns → event name.
    private static let builtinButtonPatterns: [(pattern: String, event: String)] = [
        (#"sepete|add ?to ?(cart|basket|bag)|hemen al|buy now"#, "add_to_cart"),
        (#"sepetten (çıkar|cikar|sil)|remove ?(from)? ?(cart|basket|bag)"#, "remove_from_cart"),
        (#"ödemeye geç|odeme|checkout|siparişi? tamamla|complete (the )?order"#, "begin_checkout"),
        (#"favoriden (çıkar|cikar)|remove ?(from)? ?wish ?list"#, "remove_from_wishlist"),
        (#"favori|wish ?list|beğen"#, "add_to_wishlist"),
    ]

    /// Pre-toggle label snapshot at touch-down — a wishlist/favorite toggle
    /// flips its label before `.ended`, so matching must see the .began text.
    private var beganSnapshots: [ObjectIdentifier: (buttonText: String?, candidates: [String])] = [:]
    private let beganLock = NSLock()

    func windowDidSendEvent(_ event: UIEvent, in window: UIWindow) {
        guard autoTrackTouches else { return }
        guard let touches = event.allTouches,
              let touch = touches.first, touches.count == 1
        else { return }
        if touch.phase == .began {
            if let hit = window.hitTest(touch.location(in: window), with: event) {
                var candidates: [String] = []
                var text: String?
                var node: UIView? = hit
                var hops = 0
                while let view = node, hops < 8 {
                    if text == nil {
                        text = (view as? UIButton)?.currentTitle
                            ?? (view as? UIButton)?.titleLabel?.text
                            ?? (view as? UILabel)?.text
                            ?? view.accessibilityLabel
                    }
                    if let id = view.accessibilityIdentifier { candidates.append(id) }
                    if let label = view as? UILabel, let t = label.text { candidates.append(t) }
                    node = view.superview
                    hops += 1
                }
                beganLock.lock()
                beganSnapshots[ObjectIdentifier(touch)] = (text, candidates)
                if beganSnapshots.count > 16 { beganSnapshots.removeAll() }
                beganLock.unlock()
            }
            return
        }
        guard touch.phase == .ended else { return }
        sampleScrollDepth(in: window)
        guard let hit = window.hitTest(touch.location(in: window), with: event) else { return }
        beganLock.lock()
        let began = beganSnapshots.removeValue(forKey: ObjectIdentifier(touch))
        beganLock.unlock()
        resolveTouch(hit: hit, began: began)
    }

    private func sampleScrollDepth(in root: UIView) {
        var bestArea: CGFloat = 0
        var bestPct: Int?
        func walk(_ view: UIView, depth: Int) {
            guard depth < 10 else { return }
            if let sv = view as? UIScrollView,
               !sv.isHidden, sv.alpha > 0.01,
               sv.contentSize.height > sv.bounds.height + 1,
               sv.bounds.height > 80 {
                let area = sv.bounds.width * sv.bounds.height
                if area > bestArea {
                    bestArea = area
                    let visibleBottom = max(0, sv.contentOffset.y + sv.bounds.height)
                    let pct = Int(((visibleBottom / sv.contentSize.height) * 100.0).rounded())
                    bestPct = max(1, min(100, pct))
                }
            }
            for sub in view.subviews { walk(sub, depth: depth + 1) }
        }
        walk(root, depth: 0)
        if let bestPct { recordScrollDepthPct(bestPct) }
    }

    private func swizzleApplicationOpen() {
        Self.swizzle(UIApplication.self,
                     #selector(UIApplication.open(_:options:completionHandler:)),
                     #selector(UIApplication.loopsai_open(_:options:completionHandler:)))
    }

    /// Collects text/identifier/class candidates from the hit view's
    /// hierarchy; fires the matching builtin/remote rule as a 300 ms
    /// fallback.
    private func resolveTouch(hit: UIView, began: (buttonText: String?, candidates: [String])?) {
        var buttonText = began?.buttonText
        var identifier: String?
        var classNames: [String] = []
        var candidates = began?.candidates ?? []
        var node: UIView? = hit
        var hops = 0
        while let view = node, hops < 8 {
            if identifier == nil { identifier = view.accessibilityIdentifier }
            if buttonText == nil {
                if let button = view as? UIButton {
                    buttonText = button.currentTitle ?? button.titleLabel?.text
                } else if let label = view as? UILabel {
                    buttonText = label.text
                } else {
                    buttonText = view.accessibilityLabel
                }
            }
            // Cell/card-scope product attribution — every identifier and
            // label text within the touched branch is a catalog candidate.
            if let id = view.accessibilityIdentifier { candidates.append(id) }
            if let label = view as? UILabel, let text = label.text { candidates.append(text) }
            classNames.append(String(describing: type(of: view)))
            // Stop climbing at the cell boundary: a product id/name outside
            // the touched cell belongs to a sibling product.
            if view is UITableViewCell || view is UICollectionViewCell {
                Self.collectCellTexts(in: view, into: &candidates)
                break
            }
            node = view.superview
            hops += 1
        }
        guard let event = matchTouch(buttonText: buttonText, identifier: identifier, classNames: classNames)
        else { return }
        // Bind to the core alive at touch time — an agent switch before the
        // 300 ms window closes must not attribute the old touch (and its
        // cart mutation) to the new agent's pipeline.
        let capturedCore = LoopsAIAnalytics.coreSnapshot
        let capturedPath = capturedCore?.emitter.routeAttributionPath ?? "/"
        let capturedDetailCtx = capturedCore?.emitter.currentScreenContext

        workQueue.asyncAfter(deadline: .now() + 0.300) { [candidates] in
            let liveCore = LoopsAIAnalytics.coreSnapshot
            guard AutoTracker.shared.autoTrackTouches,
                  let core = capturedCore ?? liveCore,
                  capturedCore == nil || liveCore === capturedCore,
                  core.isStarted,
                  !core.consent.isRevoked
            else { return }
            let dedup = Dedup.shared
            var productEntry = ProductCatalog.shared.firstMatch(candidates: candidates)
            var productId = productEntry.flatMap { ProductCatalog.productId(in: $0) } ?? ""
            if productId.isEmpty, let ctx = capturedDetailCtx ?? core.emitter.currentScreenContext,
               case .detail(let item) = ctx, let item, let safePid = item.safeProductId {
                productId = safePid
                productEntry = item.wireObject()
            }
            if event == "begin_checkout" && dedup.wasCheckoutEmittedThisVisit() { return }
            if dedup.consumeWidgetAction(name: event) { return }
            if dedup.wasRecentlyFiredViaDom(name: event, productId: productId) { return }
            var props: [String: Any] = ["dom_observed": true]
            if !productId.isEmpty {
                props["product_id"] = productId
                if let entry = productEntry {
                    props["items"] = [entry]
                }
            }
            core.emitter.track(event, path: capturedPath,
                               properties: props, sanitize: false)
            // A host/Firebase reflection of this action arriving late gets
            // consumed instead of double-emitting.
            dedup.markNativeFallback(name: event, productId: productId)
            if event == "add_to_cart", let entry = productEntry {
                core.store.rememberCartItem(entry)
            }
            if event == "remove_from_cart", !productId.isEmpty {
                core.store.forgetCartItem(productId)
            }
        }
    }

    private func matchTouch(
        buttonText: String?,
        identifier: String?,
        classNames: [String]
    ) -> String? {
        if let rules = LoopsAIAnalytics.coreSnapshot?.remoteRules {
            for className in classNames {
                if let hit = RulesEngine(rules: rules).matchTouchEvent(
                    buttonText: buttonText, identifier: identifier, className: className) {
                    return hit
                }
            }
        }
        guard let text = buttonText?.lowercased() else { return nil }
        for (pattern, event) in Self.builtinButtonPatterns {
            if text.range(of: pattern, options: .regularExpression) != nil { return event }
        }
        return nil
    }

    // MARK: - Helpers

    private static func collectCellTexts(in view: UIView, into candidates: inout [String], depth: Int = 0) {
        guard depth < 6, candidates.count < 24 else { return }
        if let id = view.accessibilityIdentifier, !id.isEmpty { candidates.append(id) }
        if let label = view as? UILabel, let text = label.text, !text.isEmpty { candidates.append(text) }
        for sub in view.subviews { collectCellTexts(in: sub, into: &candidates, depth: depth + 1) }
    }

    private static func slug(_ name: String) -> String {
        let separated = name
            .replacingOccurrences(of: #"([a-z0-9])([A-Z])"#, with: "$1-$2", options: .regularExpression)
            .replacingOccurrences(of: #"([A-Z]+)([A-Z][a-z])"#, with: "$1-$2", options: .regularExpression)
        let folded = separated.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: Locale(identifier: "en"))
        let cleaned = folded.replacingOccurrences(of: #"[^a-z0-9]+"#, with: "-", options: .regularExpression)
            .trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        return String(cleaned.prefix(80))
    }

    private static func swizzle(_ cls: AnyClass, _ original: Selector, _ swizzled: Selector) {
        guard let m1 = class_getInstanceMethod(cls, original),
              let m2 = class_getInstanceMethod(cls, swizzled) else { return }
        method_exchangeImplementations(m1, m2)
    }
}

// MARK: - Swizzle targets

extension UIViewController {
    @objc func loopsai_viewDidAppear(_ animated: Bool) {
        loopsai_viewDidAppear(animated)
        AutoTracker.shared.controllerDidAppear(self)
    }
}

extension UIWindow {
    @objc func loopsai_sendEvent(_ event: UIEvent) {
        loopsai_sendEvent(event)
        AutoTracker.shared.windowDidSendEvent(event, in: self)
    }
}

extension UIApplication {
    @objc func loopsai_open(
        _ url: URL,
        options: [UIApplication.OpenExternalURLOptionsKey: Any],
        completionHandler completion: ((Bool) -> Void)?
    ) {
        if AutoTracker.shared.autoTrackTouches {
            LoopsAIAnalytics.trackLinkClick(url: url.absoluteString)
        }
        loopsai_open(url, options: options, completionHandler: completion)
    }
}
