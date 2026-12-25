import Foundation
import UIKit

/// App-lifecycle observation — foreground/background transitions drive the
/// session freshness check and `screen_exit`.
///
/// - `didBecomeActive` → `onForeground` (touch session; rotate if stale).
/// - `willResignActive` → `onBackground` (`screen_exit` for the open screen).
///
/// Mirrors web behavior where user activity keeps the session alive and
/// hiding the page emits the exit event.
final class Lifecycle: @unchecked Sendable {
    private var observers: [NSObjectProtocol] = []
    private let onForeground: () -> Void
    private let onBackground: () -> Void

    init(onForeground: @escaping () -> Void, onBackground: @escaping () -> Void) {
        self.onForeground = onForeground
        self.onBackground = onBackground
    }

    func install() {
        uninstall()
        let center = NotificationCenter.default
        observers.append(center.addObserver(
            forName: UIApplication.didBecomeActiveNotification,
            object: nil, queue: nil
        ) { [weak self] _ in self?.onForeground() })
        observers.append(center.addObserver(
            forName: UIApplication.willResignActiveNotification,
            object: nil, queue: nil
        ) { [weak self] _ in self?.onBackground() })
    }

    func uninstall() {
        let center = NotificationCenter.default
        observers.forEach { center.removeObserver($0) }
        observers.removeAll()
    }
}
