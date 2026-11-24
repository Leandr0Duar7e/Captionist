import AppKit
import LSSCore
import SwiftUI

/// Menu-bar item (v0.5 redesign, research/21): status lives in the icon; a click opens a panel just
/// below the menu bar (StatusPanel) with one hero control, the language pair and settings; a right
/// click opens a small menu (About, Quit). The 5 s sound delay is always visible.
@MainActor
public final class MenuBarController: NSObject {
    public struct Selection: Equatable, Sendable {
        public var enabled: Bool
        public var source: Language
        /// nil: transcribe only.
        public var target: Language?

        public init(enabled: Bool, source: Language, target: Language?) {
            self.enabled = enabled
            self.source = source
            self.target = target
        }

        /// "English → Portuguese (Portugal)", or "Swedish captions" when transcribing.
        public var label: String {
            switch CaptionMode.resolve(source: source, target: target) {
            case .transcribe: "\(source.displayName) captions"
            case .translate(let t): "\(source.displayName) → \(t.displayName)"
            }
        }
    }

    /// What the menu-bar icon shows: it reflects real capture state (S8).
    public enum Icon: Sendable {
        case capturing, paused, preparing, off, error

        var symbol: String {
            switch self {
            case .capturing: "captions.bubble.fill"
            case .paused: "pause.circle"
            case .preparing: "hourglass"
            case .off: "captions.bubble"
            case .error: "exclamationmark.triangle"
            }
        }
    }

    public var onChange: ((Selection) -> Void)?
    public var onQuit: (() -> Void)?
    /// Caption size changed (points).
    public var onFontSize: ((Double) -> Void)?
    public var selection: Selection { model.selection }
    /// False when the delay driver is not installed: captions cannot start (v0.5, no instant mode).
    public var driverInstalled: Bool {
        get { model.driverInstalled }
        set { model.driverInstalled = newValue }
    }

    private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private var panel: StatusPanel!
    private let model: StatusModel

    public init(selection: Selection, fontSize: Double = 30) {
        model = StatusModel(selection: selection, fontSize: fontSize)
        super.init()
        model.changed = { [weak self] in self?.notify() }
        model.fontChanged = { [weak self] size in self?.onFontSize?(size) }
        model.quit = { [weak self] in self?.onQuit?() }
        panel = StatusPanel(content: StatusView(model: model))
        panel.onClose = { [weak self] in self?.item.button?.highlight(false) }
        if let button = item.button {
            button.image = NSImage(systemSymbolName: Icon.off.symbol, accessibilityDescription: "LocalSoundSubtitles")
            button.target = self
            button.action = #selector(clicked(_:))
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
        }
    }

    public func setStatus(_ text: String, icon: Icon) {
        model.status = text
        model.icon = icon
        item.button?.image = NSImage(systemSymbolName: icon.symbol, accessibilityDescription: text)
    }

    /// Turns captions on or off from code (video offer, sleep); notifies `onChange` like a click.
    public func setEnabled(_ on: Bool) {
        guard model.selection.enabled != on else { return }
        model.selection.enabled = on
        notify()
    }

    private func notify() { onChange?(model.selection) }

    /// Opens the panel as a click on the icon would (used by `--show-panel` for UI checks).
    public func showPanel() {
        guard let button = item.button, !panel.isVisible else { return }
        clicked(button)
    }

    @objc private func clicked(_ sender: NSStatusBarButton) {
        if NSApp.currentEvent?.type == .rightMouseUp {
            let menu = NSMenu()
            let about = NSMenuItem(title: "About LocalSoundSubtitles", action: #selector(about), keyEquivalent: "")
            about.target = self
            menu.addItem(about)
            menu.addItem(.separator())
            let quit = NSMenuItem(title: "Quit LocalSoundSubtitles", action: #selector(quitClicked), keyEquivalent: "q")
            quit.target = self
            menu.addItem(quit)
            item.menu = menu
            item.button?.performClick(nil)
            item.menu = nil
            return
        }
        if panel.isVisible {
            panel.close()
        } else if let window = sender.window, let screen = window.screen ?? NSScreen.main {
            model.reloadDefaults()
            let anchor = window.convertToScreen(sender.convert(sender.bounds, to: nil))
            panel.show(below: anchor, on: screen)
            sender.highlight(true)
        }
    }

    @objc private func about() { NSApp.orderFrontStandardAboutPanel(nil) }
    @objc private func quitClicked() { onQuit?() }
}

// MARK: - Model

@MainActor
@Observable
final class StatusModel {
    var selection: MenuBarController.Selection
    var status = "Starting…"
    var icon: MenuBarController.Icon = .off
    var driverInstalled = true
    var fontSize: Double
    var offerOnVideo = true
    var neverCount = 0
    var changed: () -> Void = {}
    var fontChanged: (Double) -> Void = { _ in }
    var quit: () -> Void = {}

    static let targets = Language.allCases

    init(selection: MenuBarController.Selection, fontSize: Double) {
        self.selection = selection
        self.fontSize = fontSize
        reloadDefaults()
    }

    /// Under "Captions On/Off": the live status while on, the language pair while off (no
    /// "Captions Off / Captions off").
    var subtitle: String {
        guard !selection.enabled, icon != .error else { return status }
        return selection.label
    }

    func reloadDefaults() {
        let d = UserDefaults.standard
        offerOnVideo = d.object(forKey: SettingsKey.offerOnVideo) as? Bool ?? true
        neverCount = d.stringArray(forKey: SettingsKey.neverOfferApps)?.count ?? 0
    }

    func toggle() {
        selection.enabled.toggle()
        changed()
    }

    func setSource(_ l: Language) {
        selection.source = l
        changed()
    }

    func setTarget(_ l: Language?) {
        selection.target = l
        changed()
    }

    /// Swaps spoken and target language (when a target is set).
    func swap() {
        guard let t = selection.target else { return }
        let s = selection.source
        selection.source = t
        selection.target = s
        changed()
    }

    func setOffer(_ on: Bool) {
        offerOnVideo = on
        UserDefaults.standard.set(on, forKey: SettingsKey.offerOnVideo)
    }

    /// Clears the apps the user chose "Never" for (the only per-app data kept, security-check 11-18).
    func resetNever() {
        UserDefaults.standard.removeObject(forKey: SettingsKey.neverOfferApps)
        neverCount = 0
    }
}

// MARK: - View

private struct StatusView: View {
    @Bindable var model: StatusModel

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            if model.driverInstalled { hero } else { driverMissing }
            languages
            Divider()
            settings
            HStack {
                Spacer()
                Button("Quit") { model.quit() }
                    .buttonStyle(.borderless)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(16)
        .frame(width: 320)
        .glassEffect(.regular, in: .rect(cornerRadius: 22))
    }

    private var hero: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 12) {
                Image(systemName: model.selection.enabled ? "captions.bubble.fill" : "captions.bubble")
                    .font(.system(size: 26))
                    .foregroundStyle(model.selection.enabled ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
                    .contentTransition(.symbolEffect(.replace))
                VStack(alignment: .leading, spacing: 2) {
                    Text(model.selection.enabled ? "Captions On" : "Captions Off")
                        .font(.title3.weight(.semibold))
                    Text(verbatim: model.subtitle)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
                Spacer()
            }
            Button(action: model.toggle) {
                Text(model.selection.enabled ? "Turn Off" : "Turn On")
                    .font(.headline)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 12)
            }
            // Fixed colours: the panel never activates the app, so system styles would draw greyed out.
            .buttonStyle(HeroButtonStyle(prominent: !model.selection.enabled))
            Label(
                "While captions are on, all Mac sound plays 5 s later, in sync with the picture.", systemImage: "clock"
            )
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
        }
        .padding(14)
        .background(.quaternary.opacity(0.6), in: .rect(cornerRadius: 16))
    }

    private var driverMissing: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("Audio driver needed", systemImage: "exclamationmark.triangle.fill")
                .font(.headline)
                .foregroundStyle(.orange)
            Text(
                "Captions delay the sound by 5 s so they appear on time. That needs the LocalSoundSubtitles audio driver. In Terminal, in the project folder:"
            )
            .font(.callout)
            .fixedSize(horizontal: false, vertical: true)
            Text(verbatim: "scripts/build-driver.sh\nsudo scripts/install-driver.sh <sha256>")
                .font(.system(.caption, design: .monospaced))
                .textSelection(.enabled)
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(.quaternary, in: .rect(cornerRadius: 8))
            Text("A guided installer is planned.").font(.caption).foregroundStyle(.secondary)
        }
        .padding(14)
        .background(.quaternary.opacity(0.6), in: .rect(cornerRadius: 16))
    }

    private var languages: some View {
        HStack(alignment: .bottom, spacing: 8) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Spoken").font(.caption).foregroundStyle(.secondary)
                Picker("Spoken", selection: Binding(get: { model.selection.source }, set: model.setSource)) {
                    ForEach(Language.allCases, id: \.self) { Text($0.displayName).tag($0) }
                }
                .labelsHidden()
            }
            Button(action: model.swap) { Image(systemName: "arrow.left.arrow.right") }
                .buttonStyle(.glass)
                .disabled(model.selection.target == nil)
                .help("Swap languages")
            VStack(alignment: .leading, spacing: 4) {
                Text("Captions in").font(.caption).foregroundStyle(.secondary)
                Picker("Captions in", selection: Binding(get: { model.selection.target }, set: model.setTarget)) {
                    Text("Spoken language").tag(Language?.none)
                    Divider()
                    ForEach(StatusModel.targets, id: \.self) { Text($0.displayName).tag(Language?.some($0)) }
                }
                .labelsHidden()
            }
        }
    }

    private var settings: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Image(systemName: "textformat.size").foregroundStyle(.secondary)
                Slider(value: $model.fontSize, in: 20...56, step: 2) { editing in
                    if !editing { model.fontChanged(model.fontSize) }
                }
            }
            Toggle(
                "Ask when a video starts",
                isOn: Binding(get: { model.offerOnVideo }, set: model.setOffer)
            )
            .toggleStyle(.switch)
            .controlSize(.small)
            if model.neverCount > 0 {
                Button("Ask again for \(model.neverCount) app\(model.neverCount == 1 ? "" : "s") set to Never") {
                    model.resetNever()
                }
                .buttonStyle(.borderless)
                .font(.caption)
            }
        }
    }
}

/// The hero On/Off button: accent "Turn On", neutral "Turn Off"; same look whether or not the app is active.
private struct HeroButtonStyle: ButtonStyle {
    let prominent: Bool

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(prominent ? AnyShapeStyle(.white) : AnyShapeStyle(.primary))
            .background(
                Capsule().fill(prominent ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(.quaternary))
            )
            .contentShape(Capsule())
            .opacity(configuration.isPressed ? 0.75 : 1)
            .animation(.easeOut(duration: 0.1), value: configuration.isPressed)
    }
}
