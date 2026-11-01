import AppKit
import SwiftUI

/// Click-through caption window above everything, including native fullscreen video (OVL-01..03).
public final class SubtitlePanel: NSPanel {
    public init(model: CaptionModel) {
        super.init(
            contentRect: NSRect(x: 0, y: 0, width: 1000, height: 160),
            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        level = .screenSaver
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        ignoresMouseEvents = true
        isMovable = false
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        let host = NSHostingView(rootView: CaptionView(model: model))
        host.sizingOptions = []
        contentView = host
        position()
        NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.position() }
        }
    }

    override public var canBecomeKey: Bool { false }
    override public var canBecomeMain: Bool { false }

    /// Bottom centre of the main screen, 70 % wide.
    public func position() {
        guard let screen = NSScreen.main else { return }
        let f = screen.frame
        let width = f.width * 0.7
        let height: CGFloat = 170
        setFrame(
            NSRect(x: f.midX - width / 2, y: f.minY + f.height * 0.06, width: width, height: height), display: true)
    }
}
