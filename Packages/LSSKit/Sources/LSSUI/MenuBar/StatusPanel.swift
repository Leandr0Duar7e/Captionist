import AppKit
import SwiftUI

/// The menu-bar window (v0.5, user test 11-22): like other menu-bar apps, it always opens just below
/// the menu bar, under its icon (kept inside the screen), with no arrow. It closes on a click outside,
/// on Esc, or on a second click on the icon. Non-activating: the video app keeps focus.
@MainActor
final class StatusPanel: NSPanel {
    private var monitors: [Any] = []
    var onClose: (() -> Void)?

    init<Content: View>(content: Content) {
        super.init(
            contentRect: NSRect(x: 0, y: 0, width: 340, height: 300),
            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        level = .statusBar
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle, .transient]
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        isMovable = false
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        let host = NSHostingView(rootView: content)
        host.sizingOptions = [.intrinsicContentSize]
        // Clip the window to the panel's rounded shape, so no square edge or shadow shows around it.
        host.wantsLayer = true
        host.layer?.cornerRadius = 22
        host.layer?.cornerCurve = .continuous
        host.layer?.masksToBounds = true
        contentView = host
    }

    // Key (not main) so pickers, the slider and Esc work, without activating the app.
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    /// Opens below the menu bar, centred under `anchor` (the status item button's frame on screen).
    func show(below anchor: NSRect, on screen: NSScreen) {
        if let host = contentView { setContentSize(host.fittingSize) }
        let gap: CGFloat = 6
        let margin: CGFloat = 8
        let menuBarBottom = min(anchor.minY, screen.visibleFrame.maxY)
        var x = anchor.midX - frame.width / 2
        x = max(screen.frame.minX + margin, min(x, screen.frame.maxX - frame.width - margin))
        setFrameOrigin(NSPoint(x: x.rounded(), y: (menuBarBottom - gap - frame.height).rounded()))
        alphaValue = 0
        makeKeyAndOrderFront(nil)
        invalidateShadow()  // shadow follows the rounded shape
        NSAnimationContext.runAnimationGroup {
            $0.duration = 0.12
            animator().alphaValue = 1
        }
        installMonitors()
    }

    func close(animated: Bool = true) {
        removeMonitors()
        guard isVisible else { return }
        if animated {
            NSAnimationContext.runAnimationGroup(
                {
                    $0.duration = 0.1
                    animator().alphaValue = 0
                },
                completionHandler: {
                    MainActor.assumeIsolated { self.orderOut(nil) }
                })
        } else {
            orderOut(nil)
        }
        onClose?()
    }

    /// Esc closes.
    override func cancelOperation(_ sender: Any?) { close() }

    private func installMonitors() {
        removeMonitors()
        // A click in another app or on the desktop closes the panel.
        if let m = NSEvent.addGlobalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown],
            handler: { [weak self] _ in
                MainActor.assumeIsolated { self?.close() }
            })
        {
            monitors.append(m)
        }
    }

    private func removeMonitors() {
        for m in monitors { NSEvent.removeMonitor(m) }
        monitors = []
    }
}
