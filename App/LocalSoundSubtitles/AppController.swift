import AppKit
import LSSAudio
import LSSCore
import LSSModels
import LSSRuntime
import LSSUI
import os

/// Wires menu bar, overlay, capture and engines. Engines are warmed up before capture starts,
/// and a new language pair is prepared before the old one is replaced (D-19, MENU-02).
@MainActor
final class AppController {
    private let log = Logger(subsystem: "lss", category: "app")
    private let model = CaptionModel()
    private let panel: SubtitlePanel
    private let menu: MenuBarController
    private let factory: EngineFactory?

    private var pipeline: PipelineCoordinator?
    private var switchTask: Task<Void, Never>?
    private var speechEngines: [Language: any SpeechEngine] = [:]
    private var vad: (any VoiceActivityDetector)?
    private var running: MenuBarController.Selection?
    private var gate: CaptureGate
    private var systemEvents: SystemEventsMonitor?

    init() {
        factory = try? EngineFactory()
        model.fontSize = UserDefaults.standard.object(forKey: "fontSize") as? Double ?? 30
        panel = SubtitlePanel(model: model)
        menu = MenuBarController(selection: Self.loadSelection())
        gate = CaptureGate(userEnabled: menu.selection.enabled)
        menu.onChange = { [weak self] sel in self?.apply(sel) }
        menu.onQuit = { NSApp.terminate(nil) }
    }

    func start() {
        // A previous run that ended with the delay device selected would leave the Mac silent.
        OutputRouter.recoverAtLaunch()
        menu.headStartAvailable = OutputRouter.isDriverInstalled
        panel.orderFrontRegardless()
        // S8: pause on lock, sleep and fast user switch.
        systemEvents = SystemEventsMonitor { [weak self] reason, active in self?.systemChanged(reason, active) }
        apply(menu.selection)
    }

    private func systemChanged(_ reason: CaptureGate.SystemReason, _ active: Bool) {
        log.info("system \(reason.rawValue, privacy: .public) = \(active, privacy: .public)")
        switch gate.set(reason, active: active) {
        case .pause?:
            switchTask?.cancel()
            switchTask = Task { await pause() }
        case .resume?:
            apply(menu.selection)
        case nil:
            break
        }
    }

    /// Stops capture and clears captions and history; loaded engines stay warm for the resume (S7, S8).
    private func pause() async {
        await stopPipeline()
        OutputRouter.restore()  // nothing plays the delayed sound while paused
        model.status = nil
        model.state = .empty
        menu.setStatus("Paused", icon: .paused)
    }

    func shutdown() {
        OutputRouter.restore()  // first: quitting must never leave the Mac silent
        let p = pipeline
        pipeline = nil
        Task { await p?.stop() }
    }

    // MARK: - Selection

    private static func loadSelection() -> MenuBarController.Selection {
        let d = UserDefaults.standard
        let source = d.string(forKey: "source").flatMap(Language.init(rawValue:)) ?? .english
        let target: Language? =
            d.object(forKey: "target") == nil
            ? .portuguesePT : d.string(forKey: "target").flatMap(Language.init(rawValue:))
        return .init(
            enabled: d.object(forKey: "enabled") as? Bool ?? true, source: source, target: target,
            headStart: false)  // D-34: sync always starts off; all sound is delayed while it is on
    }

    private func save(_ s: MenuBarController.Selection) {
        let d = UserDefaults.standard
        d.set(s.enabled, forKey: "enabled")
        d.set(s.source.rawValue, forKey: "source")
        d.set(s.target?.rawValue ?? "", forKey: "target")
    }

    private func apply(_ selection: MenuBarController.Selection) {
        save(selection)
        gate.setUser(selection.enabled)
        switchTask?.cancel()
        switchTask = Task { await switchTo(selection) }
    }

    private func label(_ s: MenuBarController.Selection) -> String {
        let base =
            switch CaptionMode.resolve(source: s.source, target: s.target) {
            case .transcribe: "\(s.source.displayName) captions"
            case .translate(let t): "\(s.source.displayName) → \(t.displayName)"
            }
        return s.headStart ? base + " · synced" : base
    }

    // MARK: - Pipeline lifecycle

    private func switchTo(_ selection: MenuBarController.Selection) async {
        guard selection.enabled else {
            await stopPipeline()
            OutputRouter.restore()
            model.status = nil
            model.state = .empty
            menu.setStatus("Captions off", icon: .off)
            return
        }
        guard gate.allowsCapture else {
            await pause()
            return
        }
        if running == selection, pipeline != nil { return }
        menu.setStatus("Preparing \(label(selection))…", icon: .preparing)
        if pipeline == nil { model.status = "Preparing \(label(selection))…" }
        do {
            guard let factory else { throw ModelRegistry.RegistryError.catalogMissing }
            guard SandboxCheck.isSandboxedOrDebug else { throw SandboxCheck.NotSandboxed() }
            let mode = CaptionMode.resolve(source: selection.source, target: selection.target)
            // S1: hash this selection's models before any engine opens them (once per launch, off the main actor).
            let registry = factory.registry
            let ids = EngineFactory.requiredModels(source: selection.source, target: selection.target)
            try await Task.detached(priority: .userInitiated) { try registry.verify(ids) }.value
            let speech = try await speechEngine(for: selection.source, factory: factory)
            let vad = try await loadedVAD(factory: factory)
            var plan: TranslationPlan?
            if case .translate(let target) = mode {
                plan = try factory.translationPlan(from: selection.source, to: target)
                if let plan {
                    try await plan.commit.prepare(from: selection.source, to: target)
                    try await plan.draft?.prepare(from: selection.source, to: target)
                }
            }
            if Task.isCancelled { return }
            await stopPipeline()
            await speech.reset()
            await vad.reset()

            // Head-start mode (D-34): route the output through the delay device; the capture plays the
            // sound to the real device 1.5 s later. Otherwise make sure the output is the real device.
            var playback: SystemAudioCapture.Playback?
            if selection.headStart, OutputRouter.isDriverInstalled {
                playback = .init(realDeviceUID: try OutputRouter.enable())
            } else {
                OutputRouter.restore()
            }
            let capture = SystemAudioCapture(playback: playback) { [weak self] event in
                Task { @MainActor in self?.captureEvent(event) }
            }
            var config = PipelineCoordinator.Configuration(source: selection.source, mode: mode)
            config.playbackDelay = playback?.delay
            let p = PipelineCoordinator(
                config: config, audio: capture, speech: speech, vad: vad,
                plan: plan,
                onCaption: { [model] state in await MainActor.run { model.state = state } },
                onEvent: { [log] event in
                    // S7: error text may contain transcript words.
                    if case .error(let e) = event { log.error("pipeline error: \(e, privacy: .private)") }
                })
            try await p.start()
            pipeline = p
            running = selection
            model.status = nil
            menu.setStatus("Listening: \(label(selection))", icon: .capturing)
            log.info("pipeline running: \(self.label(selection), privacy: .public)")
        } catch let failure as ModelIntegrity.Failure {
            // Log only the model id; the file path stays private (S7).
            log.error(
                "model check failed: \(failure.model, privacy: .public) \(failure.description, privacy: .private)")
            model.status = "Model check failed (\(failure.model)). Re-run scripts/setup-models.sh."
            menu.setStatus("Error: model check failed (\(failure.model))", icon: .error)
        } catch {
            log.error("switch failed: \(String(describing: error), privacy: .private)")
            model.status = nil
            menu.setStatus("Error: \(error)", icon: .error)
        }
    }

    private func stopPipeline() async {
        let p = pipeline
        pipeline = nil
        running = nil
        await p?.stop()
    }

    private func speechEngine(for source: Language, factory: EngineFactory) async throws -> any SpeechEngine {
        if let e = speechEngines[source] { return e }
        let e = try factory.speechEngine(for: source)
        try await e.load()
        try await e.warmUp()
        speechEngines[source] = e
        return e
    }

    private func loadedVAD(factory: EngineFactory) async throws -> any VoiceActivityDetector {
        if let vad { return vad }
        let v = try factory.vad()
        try await v.load()
        vad = v
        return v
    }

    private func captureEvent(_ event: SystemAudioCapture.Event) {
        // The user picked another sound output while head-start mode was on: turn the mode off
        // (the delayed playback would otherwise go on to a device nobody chose).
        if case .rebuilt(let reason) = event, reason == "default output changed", running?.headStart == true,
            !OutputRouter.isActive
        {
            log.info("head start off: output changed by the user")
            menu.setHeadStart(false)
            apply(menu.selection)
            return
        }
        switch event {
        case .silentWhilePlaying:
            model.status =
                "No sound captured yet. If audio is playing, check System Settings › Privacy & Security › Screen & System Audio Recording."
        case .recovered:
            model.status = nil
        case .failed(let e):
            menu.setStatus("Capture error: \(e)", icon: .error)
        default:
            break
        }
    }
}

/// Release builds refuse to capture unless they run in the App Sandbox (S5).
enum SandboxCheck {
    struct NotSandboxed: Error, CustomStringConvertible {
        var description: String { "this build is not sandboxed" }
    }

    static var isSandboxedOrDebug: Bool {
        #if DEBUG
            return true
        #else
            guard let task = SecTaskCreateFromSelf(nil),
                let value = SecTaskCopyValueForEntitlement(task, "com.apple.security.app-sandbox" as CFString, nil)
            else { return false }
            return (value as? Bool) == true
        #endif
    }
}
