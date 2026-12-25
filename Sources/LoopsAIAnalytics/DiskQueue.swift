import CryptoKit
import Foundation

/// Persistent NDJSON event queue — one compact JSON object per line.
final class DiskQueue: @unchecked Sendable {
    static let defaultMaxEvents = 200
    static let defaultMaxTotalBytes = 1_024 * 1_024
    private static let commerceEvents: Set<String> = ["purchase_completed", "begin_checkout", "add_to_cart"]

    private static var defaultDirectory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("com.loopsai.analytics", isDirectory: true)
    }

    private struct Entry {
        let data: Data
        let isCommerce: Bool

        init(data: Data, eventName: String?) {
            self.data = data
            isCommerce = eventName.map(DiskQueue.commerceEvents.contains) ?? false
        }
    }

    private let fileURL: URL
    private let maxEvents: Int
    private let maxTotalBytes: Int
    private let lock = NSLock()
    private var entries: [Entry]

    /// Partitioned by agent and ingest endpoint so events never replay to another receiver.
    convenience init(agentId: String, endpoint: URL) {
        var components = URLComponents(url: endpoint, resolvingAgainstBaseURL: true)
        components?.scheme = endpoint.scheme?.lowercased()
        components?.host = endpoint.host?.lowercased()
        var destination = components?.string ?? endpoint.absoluteString
        while destination.hasSuffix("/") { destination.removeLast() }
        let digest = SHA256.hash(data: Data(destination.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
        self.init(fileURL: Self.defaultDirectory.appendingPathComponent("\(Self.filePrefix(agentId))\(digest).jsonl"))
    }

    init(
        fileURL: URL,
        maxEvents: Int = DiskQueue.defaultMaxEvents,
        maxTotalBytes: Int = DiskQueue.defaultMaxTotalBytes
    ) {
        self.fileURL = fileURL
        self.maxEvents = maxEvents
        self.maxTotalBytes = maxTotalBytes
        let stored = (try? Data(contentsOf: fileURL)) ?? Data()
        entries = stored.split(separator: UInt8(ascii: "\n")).compactMap { line in
            let data = Data(line)
            guard let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
            return Entry(data: data, eventName: object["name"] as? String)
        }
        enforceBudget()
    }

    static func removeAllPersisted() {
        try? FileManager.default.removeItem(at: defaultDirectory)
    }

    static func removePersisted(agentId: String) {
        let files = (try? FileManager.default.contentsOfDirectory(at: defaultDirectory, includingPropertiesForKeys: nil)) ?? []
        for file in files where file.lastPathComponent.hasPrefix(filePrefix(agentId)) {
            try? FileManager.default.removeItem(at: file)
        }
    }

    private static func filePrefix(_ agentId: String) -> String {
        let safeId = String(agentId.map { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" ? $0 : "_" })
        return "queue_\(safeId)."
    }

    var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return entries.count
    }

    var isEmpty: Bool { count == 0 }

    func enqueue(_ eventData: Data, eventName: String?) {
        lock.lock()
        defer { lock.unlock() }
        entries.append(Entry(data: eventData, eventName: eventName))
        enforceBudget()
        persist()
    }

    func peekBatch(maxCount: Int, maxBytes: Int) -> [Data] {
        lock.lock()
        defer { lock.unlock() }
        var batch: [Data] = []
        var bytes = 0
        for entry in entries.prefix(maxCount) {
            bytes += entry.data.count
            // Two or more events travel as a JSON array: brackets plus separating commas.
            let wireBytes = batch.isEmpty ? bytes : bytes + batch.count + 2
            if wireBytes > maxBytes { break }
            batch.append(entry.data)
        }
        return batch
    }

    /// Removes by content, not position: eviction may shift the head while a batch is in flight.
    func remove(_ batch: [Data]) {
        lock.lock()
        defer { lock.unlock() }
        for sent in batch {
            if let index = entries.firstIndex(where: { $0.data == sent }) { entries.remove(at: index) }
        }
        persist()
    }

    func clear() {
        lock.lock()
        defer { lock.unlock() }
        entries.removeAll()
        persist()
    }

    private func enforceBudget() {
        var totalBytes = entries.reduce(0) { $0 + $1.data.count + 1 }
        while !entries.isEmpty, entries.count > maxEvents || totalBytes > maxTotalBytes {
            let index = entries.firstIndex { !$0.isCommerce } ?? 0
            totalBytes -= entries.remove(at: index).data.count + 1
        }
    }

    private func persist() {
        guard !entries.isEmpty else {
            try? FileManager.default.removeItem(at: fileURL)
            return
        }
        var contents = Data()
        for entry in entries {
            contents.append(entry.data)
            contents.append(UInt8(ascii: "\n"))
        }
        let directory = fileURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        guard (try? contents.write(to: fileURL, options: .atomic)) != nil else { return }
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        // An atomic write replaces the file, which drops its resource values.
        var file = fileURL
        try? file.setResourceValues(values)
    }
}
