import UIKit
import WebKit
import LoopsAIAnalytics

/// Entry point for presenting the Loops AI chat experience.
///
/// Use ``present(from:config:style:delegate:)`` to show the chat modally
/// (full-screen or as a sheet) or ``push(from:config:delegate:)`` to push it
/// onto a navigation stack. For SwiftUI, use ``LoopsAIChatView`` instead.
public enum LoopsAIChat {

    /// Present the chat from a host view controller.
    /// - Parameters:
    ///   - viewController: the presenting view controller.
    ///   - config: agent id, environment, context, feature flags, analytics.
    ///   - style: `.fullScreen`, `.sheet(_:)`, or `.push`.
    ///   - delegate: optional host callbacks (ready/message/responding/quote/error).
    /// - Returns: the created ``LoopsAIChatViewController`` for further driving.
    @discardableResult
    public static func present(
        from viewController: UIViewController,
        config: LoopsAIChatConfig,
        style: LoopsAIChatPresentationStyle = .fullScreen,
        delegate: LoopsAIChatDelegate? = nil,
        cartHandler: LoopsAICartHandler? = nil
    ) -> LoopsAIChatViewController {
        let chatVC = LoopsAIChatViewController(config: config, delegate: delegate, cartHandler: cartHandler)

        switch style {
        case .fullScreen:
            chatVC.modalPresentationStyle = .fullScreen

        case .sheet(let sheetConfig):
            chatVC.modalPresentationStyle = .pageSheet
            if let sheet = chatVC.sheetPresentationController {
                sheet.detents = sheetConfig.detents
                sheet.prefersGrabberVisible = sheetConfig.prefersGrabberVisible
                sheet.prefersScrollingExpandsWhenScrolledToEdge = false
            }
            chatVC.isModalInPresentation = !sheetConfig.isInteractiveDismissEnabled

        case .push:
            guard let nav = viewController.navigationController else {
                chatVC.modalPresentationStyle = .fullScreen
                viewController.present(chatVC, animated: true)
                return chatVC
            }
            nav.pushViewController(chatVC, animated: true)
            return chatVC
        }

        viewController.present(chatVC, animated: true)
        return chatVC
    }

    @discardableResult
    public static func push(
        from navigationController: UINavigationController,
        config: LoopsAIChatConfig,
        delegate: LoopsAIChatDelegate? = nil,
        cartHandler: LoopsAICartHandler? = nil
    ) -> LoopsAIChatViewController {
        let chatVC = LoopsAIChatViewController(config: config, delegate: delegate, cartHandler: cartHandler)
        navigationController.pushViewController(chatVC, animated: true)
        return chatVC
    }

    /// Query whether this iOS SDK channel is **active** (server-controlled), so you
    /// can show or hide your chat entry point without shipping an app update. Reads
    /// the per-platform `iosEnabled` flag from the dashboard, falling back to the
    /// web `embedEnabled` gate when the iOS channel is unset.
    ///
    /// Fails **open** (`true`) on a network/parse error, matching the web behavior.
    /// `completion` is delivered on the main thread.
    public static func fetchAvailability(
        agentId: String,
        environment: LoopsEnvironment = .production,
        analytics: LoopsAnalyticsConfig = .default,
        completion: @escaping (Bool) -> Void
    ) {
        // Zero-touch cold start: a pre-chat availability probe also starts
        // the analytics collector, so catalog/detail steps before the first
        // chat open are not lost.
        LoopsAnalyticsCoordinator.shared.ensureStarted(
            agentId: agentId,
            environment: environment,
            analytics: analytics
        )
        let url = environment.baseURL.appendingPathComponent("api/embed/\(agentId)/style")
        URLSession.shared.dataTask(with: url) { data, _, error in
            var available = true
            if error == nil, let data,
               let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                if let iosEnabled = json["iosEnabled"] as? Bool {
                    available = iosEnabled
                } else if let embedEnabled = json["embedEnabled"] as? Bool {
                    available = embedEnabled
                }
            }
            DispatchQueue.main.async { completion(available) }
        }.resume()
    }

    /// Set the analytics consent state before any chat is presented — the
    /// collector gate plus the web runtime gate on the next open. When a chat
    /// is already presented prefer
    /// ``LoopsAIChatViewController/setAnalyticsConsent(_:)``, which also
    /// notifies the live runtime.
    public static func setAnalyticsConsent(_ granted: Bool) {
        LoopsAnalyticsCoordinator.shared.setConsent(granted)
        LoopsChatWebViewPool.shared.broadcastAnalyticsConsent(granted)
    }

    /// Read-only snapshot of the current analytics session for the host's own
    /// backend calls (Search API and friends) — `{id, sessionId, userId?}`.
    /// Returns `nil` until the collector is started and consented.
    public static func getAnalyticsClientContext() -> LoopsAIAnalyticsClientContext? {
        LoopsAIAnalytics.getClientContext()
    }

    public static func fetchProductQuestions(
        agentId: String,
        productCode: String? = nil,
        productUrl: String? = nil,
        locale: String? = nil,
        environment: LoopsEnvironment = .production,
        completion: @escaping (LoopsProductQuestionsResult) -> Void
    ) {
        guard let url = LoopsProductQuestionsEndpoint.url(
            agentId: agentId,
            productCode: productCode,
            productUrl: productUrl,
            locale: locale,
            environment: environment
        ) else {
            DispatchQueue.main.async {
                completion(LoopsProductQuestionsResult(questions: [], product: nil))
            }
            return
        }
        var request = URLRequest(url: url)
        request.timeoutInterval = LoopsProductQuestionsEndpoint.requestTimeout
        URLSession.shared.dataTask(with: request) { data, response, _ in
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            let result = LoopsProductQuestionsEndpoint.parse(data: data, statusCode: status)
            DispatchQueue.main.async { completion(result) }
        }.resume()
    }

    public static func fetchProductQuestions(
        agentId: String,
        productCode: String? = nil,
        productUrl: String? = nil,
        locale: String? = nil,
        environment: LoopsEnvironment = .production
    ) async -> LoopsProductQuestionsResult {
        guard let url = LoopsProductQuestionsEndpoint.url(
            agentId: agentId,
            productCode: productCode,
            productUrl: productUrl,
            locale: locale,
            environment: environment
        ) else {
            return LoopsProductQuestionsResult(questions: [], product: nil)
        }
        var request = URLRequest(url: url)
        request.timeoutInterval = LoopsProductQuestionsEndpoint.requestTimeout
        guard let (data, response) = try? await URLSession.shared.data(for: request)
        else { return LoopsProductQuestionsResult(questions: [], product: nil) }
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        return LoopsProductQuestionsEndpoint.parse(data: data, statusCode: status)
    }

    /// Drop every kept-alive chat runtime (the warm `WKWebView` pool). Call on
    /// logout / account switch, or under memory pressure, so the next presentation
    /// cold-loads fresh. The shared HTTP cache / cookies / localStorage in the
    /// persistent data store are unaffected — use ``resetAllData(completion:)`` for
    /// a full data wipe.
    public static func clearWebCache() {
        LoopsChatWebViewPool.shared.purgeAll()
    }

    /// Erase **all** chat state in one shot — for a "reset" / logout / account
    /// switch. This:
    /// 1. drops every warm `WKWebView` (so no live runtime survives),
    /// 2. clears the native anon session (`LoopsSessionStore.reset()`), and
    /// 3. removes the web runtime's persisted data (cookies, localStorage,
    ///    IndexedDB, caches) from the default `WKWebsiteDataStore`.
    ///
    /// After this the next presentation cold-loads a brand-new pseudonymous
    /// identity and conversation. Safe to call from the main thread.
    /// - Parameters:
    ///   - sessionStore: the store to wipe (defaults to a fresh `UserDefaults`-backed
    ///     store — correct when the host lets the SDK own the session).
    ///   - completion: called on the main thread once the website data is cleared.
    public static func resetAllData(
        sessionStore: LoopsSessionStore = LoopsSessionStore(),
        completion: (() -> Void)? = nil
    ) {
        LoopsChatWebViewPool.shared.purgeAll()
        sessionStore.reset()
        LoopsAIAnalytics.clearChatSessionIdentity()

        let store = WKWebsiteDataStore.default()
        let types = WKWebsiteDataStore.allWebsiteDataTypes()
        store.removeData(ofTypes: types, modifiedSince: .distantPast) {
            if Thread.isMainThread {
                completion?()
            } else {
                DispatchQueue.main.async { completion?() }
            }
        }
    }
}
