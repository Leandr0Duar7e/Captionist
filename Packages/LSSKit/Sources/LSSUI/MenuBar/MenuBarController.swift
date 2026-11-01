import AppKit
import LSSCore

/// Menu-bar item: on/off, source language, translate-to, status (ARCHITECTURE §2 MenuBar).
@MainActor
public final class MenuBarController: NSObject, NSMenuDelegate {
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
    }

    public var onChange: ((Selection) -> Void)?
    public var onQuit: (() -> Void)?
    public private(set) var selection: Selection
    private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private var status = "Starting…"

    public init(selection: Selection) {
        self.selection = selection
        super.init()
        item.button?.image = NSImage(
            systemSymbolName: "captions.bubble", accessibilityDescription: "LocalSoundSubtitles")
        let menu = NSMenu()
        menu.delegate = self
        item.menu = menu
        rebuild()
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

    public func setStatus(_ text: String, icon: Icon) {
        status = text
        item.button?.image = NSImage(systemSymbolName: icon.symbol, accessibilityDescription: text)
        rebuild()
    }

    public func menuNeedsUpdate(_ menu: NSMenu) { rebuild() }

    private func rebuild() {
        guard let menu = item.menu else { return }
        menu.removeAllItems()
        let statusItem = NSMenuItem(title: status, action: nil, keyEquivalent: "")
        statusItem.isEnabled = false
        menu.addItem(statusItem)
        menu.addItem(.separator())

        let toggle = NSMenuItem(title: "Show Captions", action: #selector(toggleEnabled), keyEquivalent: "")
        toggle.target = self
        toggle.state = selection.enabled ? .on : .off
        menu.addItem(toggle)
        menu.addItem(.separator())

        let sourceMenu = NSMenu()
        for lang in Language.allCases {
            let mi = NSMenuItem(title: lang.displayName, action: #selector(pickSource(_:)), keyEquivalent: "")
            mi.target = self
            mi.representedObject = lang.rawValue
            mi.state = selection.source == lang ? .on : .off
            sourceMenu.addItem(mi)
        }
        let sourceItem = NSMenuItem(title: "Spoken Language", action: nil, keyEquivalent: "")
        sourceItem.submenu = sourceMenu
        menu.addItem(sourceItem)

        let targetMenu = NSMenu()
        let off = NSMenuItem(
            title: "Don't Translate (transcribe)", action: #selector(pickTarget(_:)), keyEquivalent: "")
        off.target = self
        off.representedObject = nil
        off.state = selection.target == nil ? .on : .off
        targetMenu.addItem(off)
        targetMenu.addItem(.separator())
        for lang in [Language.english, .portuguesePT, .portugueseBR, .swedish] {
            let mi = NSMenuItem(title: lang.displayName, action: #selector(pickTarget(_:)), keyEquivalent: "")
            mi.target = self
            mi.representedObject = lang.rawValue
            mi.state = selection.target == lang ? .on : .off
            if lang.isSameLanguage(as: selection.source) { mi.title += " (transcribe)" }
            targetMenu.addItem(mi)
        }
        let targetItem = NSMenuItem(title: "Translate To", action: nil, keyEquivalent: "")
        targetItem.submenu = targetMenu
        menu.addItem(targetItem)
        menu.addItem(.separator())

        let quit = NSMenuItem(title: "Quit LocalSoundSubtitles", action: #selector(quit), keyEquivalent: "q")
        quit.target = self
        menu.addItem(quit)
    }

    @objc private func toggleEnabled() {
        selection.enabled.toggle()
        changed()
    }

    @objc private func pickSource(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, let lang = Language(rawValue: raw) else { return }
        selection.source = lang
        changed()
    }

    @objc private func pickTarget(_ sender: NSMenuItem) {
        selection.target = (sender.representedObject as? String).flatMap(Language.init(rawValue:))
        changed()
    }

    @objc private func quit() { onQuit?() }

    private func changed() {
        rebuild()
        onChange?(selection)
    }
}
