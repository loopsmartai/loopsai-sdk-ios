import Foundation

/// Consent gate — the native analogue of `zest:consent-granted` /
/// `zest:consent-revoked` and web `core/consent.ts`. Revocation is one-way: a
/// later grant rebuilds the pipeline instead of resetting this flag.
final class Consent: @unchecked Sendable {
    private var revoked = false
    private let queue = DispatchQueue(label: "com.loopsai.analytics.consent")

    var isRevoked: Bool { queue.sync { revoked } }

    func markRevoked() { queue.sync { revoked = true } }
}
