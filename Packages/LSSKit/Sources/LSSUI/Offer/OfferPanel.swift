import AppKit
import LSSCore
import SwiftUI

/// "Video playing in Chrome: turn on captions?" (v0.5, research/20 WP8, research/21).
///
/// Security (security-check 11-18): it only offers. It never takes focus (non-activating, never key),
/// so Return or Space can't accept it; only a click on "Turn On" starts captions. Dismisses itself.
@MainActor
public final class OfferPanel: NSPanel {
    public enum Choice: Sendable { case turnOn, notNow, never }

    private var onChoice: ((Choice) -> Void)?
    private var dismissTask: Task<Void, Never>?
    private var shownAt = 0.0

    public init() {
        super.init(
            contentRect: NSRect(x: 0, y: 0, width: 340, height: 120),
            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        level = .statusBar
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        isMovable = false
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
    }

    override public var canBecomeKey: Bool { false }
    override public var canBecomeMain: Bool { false }

    /// Shows the offer for `appName`, top right under the menu bar; `onChoice` runs once.
    public func offer(appName: String, onChoice: @escaping (Choice) -> Void) {
        self.onChoice = onChoice
        let view = OfferView(appName: appName) { [weak self] choice in self?.finish(choice) }
        let host = FirstClickHostingView(rootView: view)
        host.sizingOptions = [.intrinsicContentSize]
        contentView = host
        setContentSize(host.fittingSize)
        if let screen = NSScreen.main {
            let f = screen.visibleFrame
            setFrameOrigin(NSPoint(x: f.maxX - frame.width - 12, y: f.maxY - frame.height - 8))
        }
        alphaValue = 0
        orderFrontRegardless()
        shownAt = ProcessInfo.processInfo.systemUptime
        NSAnimationContext.runAnimationGroup {
            $0.duration = 0.2
            animator().alphaValue = 1
        }
        dismissTask?.cancel()
        dismissTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(8))
            if !Task.isCancelled { self?.finish(.notNow) }
        }
    }

    public func dismiss() { finish(nil) }

    private func finish(_ choice: Choice?) {
        // A click already in flight when the panel appeared must not turn captions on.
        if choice == .turnOn || choice == .never,
            !OfferClickGuard.accepts(shownAt: shownAt, now: ProcessInfo.processInfo.systemUptime)
        {
            return
        }
        dismissTask?.cancel()
        dismissTask = nil
        let callback = onChoice
        onChoice = nil
        orderOut(nil)
        contentView = nil
        if let choice { callback?(choice) }
    }
}

/// Buttons in a window that never becomes key must take the first click.
private final class FirstClickHostingView<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

private struct OfferView: View {
    let appName: String
    let choose: (OfferPanel.Choice) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: "captions.bubble.fill")
                    .font(.title2)
                    .foregroundStyle(.tint)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Video playing in \(appName)")
                        .font(.headline)
                    Text("Turn on captions? All Mac sound will play 5 s later, in sync with the picture.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            HStack(spacing: 8) {
                Button("Never for \(appName)") { choose(.never) }
                    .buttonStyle(.borderless)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Not Now") { choose(.notNow) }
                    .buttonStyle(.glass)
                Button("Turn On") { choose(.turnOn) }
                    .buttonStyle(.glassProminent)
            }
        }
        .padding(14)
        .frame(width: 340)
        .glassEffect(.regular, in: .rect(cornerRadius: 18))
    }
}
