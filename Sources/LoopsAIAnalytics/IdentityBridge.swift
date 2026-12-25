import Foundation

/// Widget-identity read-through bridge — the native analogue of the web's
/// `loopsai_session_<agentId>` localStorage contract
/// (`restoreWidgetIdentityFromHost` in `identity/identity.ts`).
///
/// When the Loops chat SDK (`LoopsAIChatSDK`) is installed in the same app, it
/// persists the widget session in `UserDefaults.standard` under
/// `com.loopsai.chat.*` keys (`LoopsSessionStore`). Loops AI Analytics reads
/// those keys — no code dependency on the chat module — so app events emitted
/// after a chat session already carry `anon_user_id` / `conversation_id`.
///
/// Keys are read lazily on every emit: the chat SDK writes them asynchronously
/// (web `persistSession` → native), and late-arriving identity must land on
/// subsequent events — same behavior as the web widget bridge.
///
/// `anon_user_id` is never minted here — the chat session owns it. A manual
/// override exists for hosts that keep the widget identity elsewhere.
final class IdentityBridge: @unchecked Sendable {
    struct WidgetIdentity: Equatable {
        var anonUserId: String
        var conversationId: String?
    }

    private static let chatAnonKey = "com.loopsai.chat.anonUserId"
    private static let chatConversationPrefix = "com.loopsai.chat.conversationId_"

    private let defaults: UserDefaults
    private var manualOverride: WidgetIdentity?
    private var activeChatByAgent: [String: WidgetIdentity] = [:]
    private let queue = DispatchQueue(label: "com.loopsai.analytics.identity.bridge")

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    func markChatSessionActive(agentId: String, anonUserId: String?, conversationId: String?) {
        queue.sync {
            guard Sanitizer.isSafeId(agentId) else { return }
            let prev = activeChatByAgent[agentId]
            let uid: String = {
                if let u = anonUserId, Sanitizer.isSafeId(u) { return u }
                if let prevUid = prev?.anonUserId, Sanitizer.isSafeId(prevUid) { return prevUid }
                return ""
            }()
            let cid: String? = {
                if let c = conversationId, Sanitizer.isSafeId(c) { return c }
                if let prevCid = prev?.conversationId, Sanitizer.isSafeId(prevCid) { return prevCid }
                return nil
            }()
            activeChatByAgent[agentId] = WidgetIdentity(anonUserId: uid, conversationId: cid)
        }
    }

    func setWidgetIdentity(anonUserId: String, conversationId: String?) {
        queue.sync {
            guard Sanitizer.isSafeId(anonUserId) else { return }
            let cid = Sanitizer.isSafeId(conversationId) ? conversationId : nil
            manualOverride = WidgetIdentity(anonUserId: anonUserId, conversationId: cid)
        }
    }

    /// New-conversation start: drop the in-memory entry so a stale
    /// conversationId stops attaching until the next live signal.
    func invalidateActive(agentId: String) {
        queue.sync {
            activeChatByAgent.removeValue(forKey: agentId)
        }
    }

    func clearOverride() {
        queue.sync {
            manualOverride = nil
            activeChatByAgent.removeAll()
        }
    }

    func currentIdentity(agentId: String) -> WidgetIdentity? {
        queue.sync {
            if let manualOverride { return manualOverride }
            guard Sanitizer.isSafeId(agentId) else { return nil }
            let storedUid = defaults.string(forKey: Self.chatAnonKey)
            let active = activeChatByAgent[agentId]
            let activeUid = (active?.anonUserId).flatMap { Sanitizer.isSafeId($0) ? $0 : nil }
            let fallbackUid = storedUid.flatMap { Sanitizer.isSafeId($0) ? $0 : nil }
            guard let uid = activeUid ?? fallbackUid else { return nil }
            let cidRaw = active?.conversationId
                ?? (active != nil ? defaults.string(forKey: Self.chatConversationPrefix + agentId) : nil)
            let cid = Sanitizer.isSafeId(cidRaw) ? cidRaw : nil
            return WidgetIdentity(anonUserId: uid, conversationId: cid)
        }
    }
}
