import Foundation
import WebKit
import LoopsAIAnalytics

/// Native side of the `mode=sdk` bridge (native channel).
///
/// Inbound: decodes the typed envelope, enforces the origin + name allowlist, and
/// routes to the host delegate / session owner. Outbound: wraps native→web actions
/// in the same typed envelope.
final class LoopsAIChatBridge: NSObject, WKScriptMessageHandler {
    /// Must match the web runtime's `window.webkit.messageHandlers.loopsAIBridge`.
    static let handlerName = "loopsAIBridge"

    /// The long-lived engine this bridge belongs to. Persistent actions (`ready`,
    /// `persistSession`, `trackEvent`) are handled on the engine so they survive
    /// while the chat is closed; UI actions route to `engine.presenter`.
    weak var engine: LoopsChatEngine?

    /// Hosts allowed to drive the bridge. The VC injects the custom `baseURL` host.
    var allowedHosts: Set<String> = [
        "chat.loopsai.com"
    ]

    // MARK: - Inbound (web → native)

    func userContentController(
        _ userContentController: WKUserContentController,
        didReceive message: WKScriptMessage
    ) {
        guard message.name == Self.handlerName else { return }

        // Origin allowlist + main-frame only.
        if let host = message.frameInfo.request.url?.host,
           !allowedHosts.contains(host) {
            return
        }
        guard message.frameInfo.isMainFrame else { return }

        guard let inbound = LoopsAIInboundMessage(body: message.body) else { return }
        guard let action = LoopsAIBridgeProtocol.WebAction(rawValue: inbound.name) else {
            // Unknown name → ignored per contract.
            return
        }

        DispatchQueue.main.async { [weak self] in
            self?.handle(action, message: inbound)
        }
    }

    private func handle(_ action: LoopsAIBridgeProtocol.WebAction, message: LoopsAIInboundMessage) {
        guard let engine else { return }
        let payload = message.payload

        // Persistent actions — handled on the engine even with no controller
        // attached, so nothing is lost while the chat is closed in the background.
        switch action {
        case .ready:
            engine.markReady()
            return
        case .persistSession:
            engine.sessionStore.apply(persistSession: payload)
            return
        case .trackEvent:
            engine.handleTrackEvent(payload)
            return
        case .zestEvent:
            // A second agent's chat starting analytics does not stop this
            // engine's webview from staying warm and still posting events —
            // only forward when this engine's agent is the active one. On an
            // uncached launch `_currentAgentId` is still nil until the remote
            // config creates the core — the coordinator's pending agent is
            // the correct check there so early impressions aren't dropped.
            guard engine.config.agentId ==
                (LoopsAIAnalytics._currentAgentId ?? LoopsAnalyticsCoordinator.shared.pendingAgentId)
            else { return }
            LoopsAIAnalytics.handleWidgetBridgeEvent(payload)
            return
        case .conversationActive:
            LoopsAIAnalytics.markChatSessionActive(
                agentId: engine.config.agentId, anonUserId: nil, conversationId: nil)
            guard let vc = engine.presenter else { return }
            vc.delegate?.loopsAIChatDidBecomeConversationActive(vc)
            return
        case .overlayOpen, .overlayClosed:
            engine.webOverlayDidChange(opened: action == .overlayOpen)
        default:
            break
        }

        // UI actions — require a live presenter; dropped when the chat is closed.
        guard let vc = engine.presenter else { return }
        let delegate = vc.delegate

        switch action {
        case .closeChat:
            delegate?.loopsAIChatDidRequestClose(vc)

        case .openProduct, .openModule:
            feedAnalyticsProductContext(payload)
            delegate?.loopsAIChat(vc, didReceiveMessageEvent: ["action": action.rawValue, "payload": payload])

        case .openExternalUrl:
            feedAnalyticsProductContext(payload)
            if let urlString = payload["url"] as? String, let url = URL(string: urlString) {
                delegate?.loopsAIChat(vc, didRequestOpenURL: url)
            }

        case .requestTokenRefresh:
            vc.handleTokenRefreshRequest(requestId: message.requestId)

        case .respondingStateChange:
            let isResponding = (payload["isResponding"] as? Bool) ?? false
            delegate?.loopsAIChat(vc, isResponding: isResponding)

        case .productQuoteChanged:
            delegate?.loopsAIChat(vc, didChangeProductQuote: Self.parseQuote(payload))

        case .productQuestionStatus:
            vc.didReceiveProductQuestionStatus(payload)

        case .newChatStarted:
            delegate?.loopsAIChat(vc, didReceiveMessageEvent: ["action": action.rawValue])

        case .overlayOpen, .overlayClosed:
            delegate?.loopsAIChat(vc, didReceiveMessageEvent: ["action": action.rawValue])

        case .cartRequest:
            handleCartRequest(message, vc: vc)

        case .ready, .persistSession, .trackEvent, .zestEvent, .conversationActive:
            break  // handled above
        }
    }

    /// Widget-driven product navigation feeds the analytics session catalog
    /// — the touched product can then be attributed on subsequent native
    /// screens (detail screen the host opens).
    private func feedAnalyticsProductContext(_ payload: [String: Any]) {
        let product = (payload["product"] as? [String: Any]) ?? payload
        let code = (product["code"] as? String)
            ?? (product["productCode"] as? String)
            ?? (product["product_id"] as? String)
        guard let code, !code.isEmpty else { return }
        var fields: [String: Any] = ["product_id": code]
        for (key, target) in ["name": "item_name", "price": "price", "currency": "currency"] {
            if let v = product[key] { fields[target] = v }
        }
        ProductCatalog.shared.remember(productId: code, fields: fields)
        LoopsAIAnalytics.updateProductContext(
            productCode: code,
            productName: product["name"] as? String,
            productPrice: product["price"] as? String,
            productCurrency: product["currency"] as? String,
            pageType: "detail",
            agentId: engine?.config.agentId
        )
    }

    private func handleCartRequest(_ message: LoopsAIInboundMessage, vc: LoopsAIChatViewController) {
        guard let webView = vc.webView else { return }
        let payload = message.payload
        let requestId = message.requestId ?? (payload["requestId"] as? String) ?? ""
        let operationRaw = payload["operation"] as? String
        let quantity: Int?
        if let intValue = payload["quantity"] as? Int {
            quantity = intValue
        } else if let numberValue = payload["quantity"] as? NSNumber {
            quantity = numberValue.intValue
        } else {
            quantity = nil
        }
        guard let operationRaw, let operation = LoopsCartOperation(rawValue: operationRaw) else {
            let result = LoopsCartResult(
                requestId: requestId,
                success: false,
                reason: .unknownError
            )
            sendCartResult(result, operationRawValue: operationRaw, to: webView)
            return
        }
        let request = LoopsCartRequest(
            requestId: requestId,
            operation: operation,
            productCode: payload["productCode"] as? String,
            quantity: quantity
        )
        vc.handleCartRequest(request)
    }

    private static func parseQuote(_ payload: [String: Any]) -> LoopsProductQuote? {
        // A null/empty product clears the quote.
        guard let product = payload["product"] as? [String: Any],
              let code = (product["code"] as? String) ?? (product["productCode"] as? String)
        else { return nil }
        return LoopsProductQuote(
            code: code,
            name: product["name"] as? String,
            image: product["image"] as? String,
            vtoEnabled: (product["vtoEnabled"] as? Bool) ?? false
        )
    }

    // MARK: - Outbound (native → web)

    func send(
        _ action: LoopsAIBridgeProtocol.NativeAction,
        payload: [String: Any] = [:],
        requestId: String? = nil,
        to webView: WKWebView
    ) {
        var envelope: [String: Any] = [
            "protocolVersion": LoopsAIBridgeProtocol.version,
            "type": LoopsAIBridgeProtocol.messageType,
            "name": action.rawValue,
            "payload": payload
        ]
        if let requestId { envelope["requestId"] = requestId }
        inject(envelope, into: webView)
    }

    func sendInitConfig(to webView: WKWebView, config: LoopsAIChatConfig, hasCartHandler: Bool = false) {
        // Merge any explicit flow-mode flag overrides; absent flags keep the
        // server-resolved agent config.
        var cfg: [String: Any] = ["alwaysShowCloseButton": false]
        if config.showCloseButton { cfg["headerActionSlotWidthPx"] = config.closeButtonSlotWidth }
        if let headerLayout = config.headerLayout { cfg["headerActions"] = headerLayout.payload }
        for (key, value) in config.features.payload() { cfg[key] = value }
        // Preview overrides: load the runtime even when the web channel is inactive
        // (mirrors the web widget's designMode / developmentMode). Only sent when on.
        if config.developmentMode { cfg["developmentMode"] = true }
        if config.designMode { cfg["designMode"] = true }
        var payload: [String: Any] = ["config": cfg]
        payload["hostCapabilities"] = hasCartHandler ? ["cart"] : []
        send(.initConfig, payload: payload, to: webView)
    }

    func sendCartResult(_ result: LoopsCartResult, operation: LoopsCartOperation, to webView: WKWebView) {
        sendCartResult(result, operationRawValue: operation.rawValue, to: webView)
    }

    func sendCartResult(_ result: LoopsCartResult, operationRawValue: String?, to webView: WKWebView) {
        var payload: [String: Any] = [
            "requestId": result.requestId,
            "success": result.success
        ]
        if let operationRawValue { payload["operation"] = operationRawValue }
        if let reason = result.reason { payload["reason"] = reason.rawValue }
        if let cart = result.cart { payload["cart"] = cart.toPayload() }
        send(.cartResult, payload: payload, requestId: result.requestId, to: webView)
    }

    func sendCartUpdated(_ snapshot: LoopsCartSnapshot, to webView: WKWebView) {
        send(.cartUpdated, payload: ["cart": snapshot.toPayload()], to: webView)
    }

    func sendInitContext(to webView: WKWebView, config: LoopsAIChatConfig) {
        send(.initContext, payload: config.initialContext?.toPayload() ?? [:], to: webView)
    }

    func sendUpdateContext(to webView: WKWebView, context: LoopsAIChatContext) {
        send(.updateContext, payload: context.toPayload(), to: webView)
    }

    private func inject(_ envelope: [String: Any], into webView: WKWebView) {
        guard JSONSerialization.isValidJSONObject(envelope),
              let data = try? JSONSerialization.data(withJSONObject: envelope),
              let json = String(data: data, encoding: .utf8) else { return }

        // Deliver to the web runtime's window message listener (mode=sdk).
        let js = "window.postMessage(\(json), '*');"
        webView.evaluateJavaScript(js, completionHandler: nil)
    }
}
