import Foundation
import UIKit

/// HTTP layer — `POST {api_base_url}/v1/z/m`, batched.
///
/// - Body is a single event object, or a bare JSON array for two or more
///   (`maxBatchSize` / `maxBatchBytes`); the backend joins events by `site_session_id`.
/// - Events exceeding `maxEventBytes` are shrunk: `items` → `properties` →
///   `truncated:true`.
/// - Every event is persisted to `DiskQueue` before sending and removed on
///   2xx or a permanent 4xx. 429 / 5xx / network errors retry with the SAME
///   `event_id` (the receiver dedups on it).
/// - Network errors are swallowed silently — the host app is never affected.
///
/// Native additions: `application/json` (no CORS trick needed), a serial send
/// queue so request order matches emit order, and each send runs inside a
/// `UIBackgroundTask` so a batch flushed just before the app is backgrounded
/// still completes — the analogue of web `keepalive`/`sendBeacon`.
protocol Transporting: AnyObject {
    func post(_ event: [String: Any])
    func flush()
    func setHeld(_ held: Bool)
    func cancelAll()
    func clearPersistedQueue()
}

extension Transporting {
    func flush() {}
    func setHeld(_ held: Bool) {}
    func clearPersistedQueue() {}
}

final class Transport: Transporting, @unchecked Sendable {
    static let eventsPath = "/v1/z/m"
    static let timeout: TimeInterval = 5
    static let maxEventBytes = 24 * 1024
    static let maxBatchSize = 20
    static let maxBatchBytes = 64 * 1024
    static let defaultFlushInterval: TimeInterval = 10
    static let retryDelays: [TimeInterval] = [1, 3, 10, 30]
    static let immediateFlushEvents: Set<String> = ["purchase_completed", "begin_checkout"]

    private let baseURL: URL
    private let session: URLSession
    private let isRevoked: () -> Bool
    private let retryDelays: [TimeInterval]
    private let diskQueue: DiskQueue
    private let flushInterval: TimeInterval
    /// Serial send queue — order preserved, caller never blocks.
    private let queue = DispatchQueue(label: "com.loopsai.analytics.transport")
    private var cancelled = false
    private var held = false
    private var isDraining = false
    private var retryAttempt = 0
    private var flushTimer: DispatchWorkItem?
    private var retryTimer: DispatchWorkItem?

    convenience init(apiBaseURL: URL, agentId: String, isRevoked: @escaping () -> Bool) {
        let conf = URLSessionConfiguration.ephemeral
        conf.timeoutIntervalForRequest = Self.timeout
        self.init(
            apiBaseURL: apiBaseURL,
            isRevoked: isRevoked,
            session: URLSession(configuration: conf),
            retryDelays: Self.retryDelays,
            diskQueue: DiskQueue(agentId: agentId, endpoint: apiBaseURL)
        )
    }

    /// Test seam — inject a session backed by a stub protocol + fast retries.
    init(
        apiBaseURL: URL,
        isRevoked: @escaping () -> Bool,
        session: URLSession,
        retryDelays: [TimeInterval],
        diskQueue: DiskQueue,
        flushInterval: TimeInterval = Transport.defaultFlushInterval
    ) {
        self.baseURL = apiBaseURL
        self.isRevoked = isRevoked
        self.session = session
        self.retryDelays = retryDelays
        self.diskQueue = diskQueue
        self.flushInterval = flushInterval
    }

    // MARK: - 24KB fit (port of fitEvent)

    /// Shrinks the event under `maxEventBytes`. Returns the fitted wire object.
    static func fitEvent(_ event: [String: Any]) -> [String: Any] {
        if Sanitizer.jsonByteSize(event) <= maxEventBytes { return event }
        var fitted = event
        var props = (event["properties"] as? [String: Any]) ?? [:]
        props.removeValue(forKey: "items")
        if var ctx = props["page_context"] as? [String: Any] {
            ctx.removeValue(forKey: "items")
            props["page_context"] = ctx
        }
        if var sctx = props["screen_context"] as? [String: Any] {
            sctx.removeValue(forKey: "items")
            props["screen_context"] = sctx
        }
        props["truncated"] = true
        fitted["properties"] = Sanitizer.enforcePropKeyBudget(props)
        if Sanitizer.jsonByteSize(fitted) <= maxEventBytes { return fitted }
        fitted["properties"] = ["truncated": true]
        return fitted
    }

    func post(_ event: [String: Any]) {
        queue.async { [weak self] in
            guard let self, !self.isRevoked(), !self.cancelled else { return }
            let fitted = Self.fitEvent(event)
            guard let data = try? JSONSerialization.data(withJSONObject: fitted) else { return }
            let name = event["name"] as? String
            self.diskQueue.enqueue(data, eventName: name)
            let immediate = name.map(Self.immediateFlushEvents.contains) ?? false
            if self.retryTimer == nil, immediate || self.diskQueue.count >= Self.maxBatchSize {
                self.cancelTimers()
                self.drain()
            } else {
                self.scheduleFlush()
            }
        }
    }

    func flush() {
        queue.async { [weak self] in
            guard let self else { return }
            self.cancelTimers()
            self.retryAttempt = 0
            self.drain()
        }
    }

    /// While held, events are persisted but nothing is sent.
    func setHeld(_ held: Bool) {
        queue.async { [weak self] in self?.held = held }
    }

    /// Teardown: stops sending but keeps the disk queue. Synchronous so a
    /// replacement transport never races this one on the queue file.
    func cancelAll() {
        queue.sync {
            cancelled = true
            cancelTimers()
            session.invalidateAndCancel()
        }
    }

    func clearPersistedQueue() {
        queue.sync { diskQueue.clear() }
    }

    private func cancelTimers() {
        flushTimer?.cancel()
        flushTimer = nil
        retryTimer?.cancel()
        retryTimer = nil
    }

    private func scheduleFlush() {
        guard flushTimer == nil, retryTimer == nil else { return }
        flushTimer = schedule(after: flushInterval) { [weak self] in
            self?.flushTimer = nil
            self?.drain()
        }
    }

    private func schedule(after delay: TimeInterval, _ block: @escaping () -> Void) -> DispatchWorkItem {
        let item = DispatchWorkItem(block: block)
        queue.asyncAfter(deadline: .now() + delay, execute: item)
        return item
    }

    private func drain() {
        guard !isRevoked(), !cancelled, !held, !isDraining else { return }
        let batch = diskQueue.peekBatch(maxCount: Self.maxBatchSize, maxBytes: Self.maxBatchBytes)
        guard !batch.isEmpty else { return }
        isDraining = true
        send(batch)
    }

    private func send(_ batch: [Data]) {
        // Keep the send alive if the app backgrounds mid-flight. Begun async —
        // `DispatchQueue.main.sync` can deadlock when main is blocked on work
        // that waits for this queue; `bgFinished` closes the race where the
        // request completes before main runs the begin block.
        let bgLock = NSLock()
        var bgTask: UIBackgroundTaskIdentifier = .invalid
        var bgFinished = false
        let finishBgTask = {
            bgLock.lock()
            bgFinished = true
            let task = bgTask
            bgTask = .invalid
            bgLock.unlock()
            if task != .invalid {
                UIApplication.shared.endBackgroundTask(task)
            }
        }
        DispatchQueue.main.async {
            bgLock.lock()
            if bgFinished {
                bgLock.unlock()
                return
            }
            bgTask = UIApplication.shared.beginBackgroundTask(withName: "analytics.send") {
                finishBgTask()
            }
            bgLock.unlock()
        }

        var request = URLRequest(url: baseURL.appendingPathComponent(Self.eventsPath))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = Self.wireBody(batch)

        session.dataTask(with: request) { [weak self] _, response, error in
            let status = error == nil ? (response as? HTTPURLResponse)?.statusCode : nil
            self?.queue.async {
                self?.complete(batch, status: status)
            }
            DispatchQueue.main.async {
                finishBgTask()
            }
        }.resume()
    }

    private static func wireBody(_ batch: [Data]) -> Data {
        if batch.count == 1 { return batch[0] }
        var body = Data("[".utf8)
        body.append(Data(batch.joined(separator: Data(",".utf8))))
        body.append(Data("]".utf8))
        return body
    }

    private func complete(_ batch: [Data], status: Int?) {
        isDraining = false
        guard !isRevoked(), !cancelled else { return }
        let delivered = status.map { (200..<300).contains($0) } ?? false
        let rejected = status.map { (400..<500).contains($0) && $0 != 429 } ?? false
        if delivered || rejected {
            diskQueue.remove(batch)
            retryAttempt = 0
            drain()
            return
        }
        retryAttempt += 1
        cancelTimers()
        guard retryAttempt <= retryDelays.count else {
            retryAttempt = 0
            return
        }
        retryTimer = schedule(after: retryDelays[retryAttempt - 1]) { [weak self] in
            self?.retryTimer = nil
            self?.drain()
        }
    }
}
