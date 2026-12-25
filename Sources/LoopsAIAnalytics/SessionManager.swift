import Foundation

/// Session lifecycle — the native analogue of web `touchSession`.
///
/// Rules (web parity):
/// - Session = `{id, last_activity_at}`, rotated when the gap since
///   `last_activity_at` exceeds the idle timeout (default 30 min).
/// - Every emit touches the session first; a rotation returns `true` so the
///   caller emits `app_session_start` before the triggering event
///   (`app_session_start` → triggering event, like web's
///   `site_session_start` → `page_view` → event).
/// - `isNew` marks a session that hasn't produced its session_start yet —
///   mirrors web `sessionIsNew` so the caller knows to emit the pair.
final class SessionManager: @unchecked Sendable {
    private let store: IdentityStore
    private let idleTimeout: TimeInterval
    private var sessionId: String = ""
    private var sessionIsNew = true
    private var pendingSessionStart = false
    private let queue = DispatchQueue(label: "com.loopsai.analytics.session")

    /// Injectable clock for tests.
    var now: () -> TimeInterval = { Date().timeIntervalSince1970 }

    init(store: IdentityStore, idleTimeout: TimeInterval) {
        self.store = store
        self.idleTimeout = idleTimeout
    }

    /// Carries an unemitted `app_session_start` across same-agent reconfiguration
    /// where the outgoing core already wrote the new session to disk before
    /// draining its pending buffer.
    func preservePendingSessionStart() {
        queue.sync { pendingSessionStart = true }
    }

    /// Init-time restore — mirrors web `initIdentity`: reuse a live stored
    /// session or rotate a stale one; `isNew` reflects whether this session
    /// still owes its `app_session_start`.
    func restore() {
        queue.sync {
            let stored = store.session()
            sessionIsNew = pendingSessionStart || stored == nil || now() - stored!.lastActivityAt > idleTimeout
            pendingSessionStart = false
            _ = touchUnlocked()
        }
    }

    /// Call before every emit (and on foreground). Rotates the session when
    /// stale; returns `true` on rotation so the caller emits
    /// `app_session_start` first.
    @discardableResult
    func touch() -> Bool {
        queue.sync { touchUnlocked() }
    }

    private func touchUnlocked() -> Bool {
        let t = now()
        let stored = store.session()
        // Visitor↔session 1:1 — if the visitor changed (a different id read
        // after self-heal) the session rotates too.
        let visitor = store.visitorId(now: t, idleTimeout: idleTimeout)
        if stored == nil || t - stored!.lastActivityAt > idleTimeout || stored!.visitorId != visitor {
            sessionId = UUID().uuidString.lowercased()
            sessionIsNew = true
            store.writeSession(.init(id: sessionId, lastActivityAt: t, visitorId: visitor))
            return true
        }
        if stored!.id != sessionId { sessionId = stored!.id }
        store.writeSession(.init(id: sessionId, lastActivityAt: t, visitorId: visitor))
        return false
    }

    var isNew: Bool { queue.sync { sessionIsNew } }
    func markNotNew() { queue.sync { sessionIsNew = false } }

    var currentSessionId: String {
        queue.sync { sessionId }
    }

    func peekActiveSessionId(visitorId: String?) -> String? {
        queue.sync {
            guard let stored = store.session() else { return nil }
            if let sv = stored.visitorId, Sanitizer.isUuid(sv),
               let v = visitorId, Sanitizer.isUuid(v), sv != v {
                return nil
            }
            if now() - stored.lastActivityAt > idleTimeout { return nil }
            return stored.id
        }
    }

    func reset() {
        queue.sync {
            sessionId = ""
            sessionIsNew = true
        }
    }
}
