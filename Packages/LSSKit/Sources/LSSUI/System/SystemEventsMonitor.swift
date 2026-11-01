import AppKit
import LSSCore

/// Reports screen lock, sleep and fast-user-switch changes (S8). Works in the App Sandbox: the
/// distributed notifications are observed by name, never with a nil name.
@MainActor
public final class SystemEventsMonitor {
    public typealias Handler = @MainActor (CaptureGate.SystemReason, Bool) -> Void

    private var tokens: [(NotificationCenter, NSObjectProtocol)] = []

    public init(onChange: @escaping Handler) {
        let ws = NSWorkspace.shared.notificationCenter
        observe(ws, NSWorkspace.willSleepNotification) { onChange(.asleep, true) }
        observe(ws, NSWorkspace.didWakeNotification) { onChange(.asleep, false) }
        observe(ws, NSWorkspace.sessionDidResignActiveNotification) { onChange(.sessionInactive, true) }
        observe(ws, NSWorkspace.sessionDidBecomeActiveNotification) { onChange(.sessionInactive, false) }

        // Undocumented but long-standing names; sleep and session events above are the backstop.
        let dnc = DistributedNotificationCenter.default()
        observe(dnc, .init("com.apple.screenIsLocked"), immediate: true) { onChange(.screenLocked, true) }
        observe(dnc, .init("com.apple.screenIsUnlocked"), immediate: true) { onChange(.screenLocked, false) }
    }

    private func observe(
        _ center: NotificationCenter, _ name: Notification.Name, immediate: Bool = false,
        _ action: @escaping @MainActor () -> Void
    ) {
        let token: NSObjectProtocol
        if immediate, let dnc = center as? DistributedNotificationCenter {
            // Without .deliverImmediately the lock event can arrive only after unlock.
            let box = Observer(action)
            dnc.addObserver(
                box, selector: #selector(Observer.fire), name: name, object: nil,
                suspensionBehavior: .deliverImmediately)
            token = box
        } else {
            token = center.addObserver(forName: name, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated { action() }
            }
        }
        tokens.append((center, token))
    }

    isolated deinit {
        for (center, token) in tokens {
            if let dnc = center as? DistributedNotificationCenter, let box = token as? Observer {
                dnc.removeObserver(box)
            } else {
                center.removeObserver(token)
            }
        }
    }
}

private final class Observer: NSObject, @unchecked Sendable {
    let action: @MainActor () -> Void
    init(_ action: @escaping @MainActor () -> Void) { self.action = action }

    @objc func fire() {
        let action = self.action
        Task { @MainActor in action() }
    }
}
