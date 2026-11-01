import AppKit
import LSSAudio
import LSSCore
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
    private let factory = EngineFactory()

    private var pipeline: PipelineCoordinator?
    private var switchTask: Task<Void, Never>?
    private var speechEngines: [Language: any SpeechEngine] = [:]
    private var vad: (any VoiceActivityDetector)?
    private var running: MenuBarController.Selection?

    init() {
        model.fontSize = UserDefaults.standard.object(forKey: "fontSize") as? Double ?? 30
        panel = SubtitlePanel(model: model)
        menu = MenuBarController(selection: Self.loadSelection())
        menu.onChange = { [weak self] sel in self?.apply(sel) }
        menu.onQuit = { NSApp.terminate(nil) }
    }

    func start() {
        panel.orderFrontRegardless()
        apply(menu.selection)
    }

    func shutdown() {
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
        return .init(enabled: d.object(forKey: "enabled") as? Bool ?? true, source: source, target: target)
    }

    private func save(_ s: MenuBarController.Selection) {
        let d = UserDefaults.standard
        d.set(s.enabled, forKey: "enabled")
        d.set(s.source.rawValue, forKey: "source")
        d.set(s.target?.rawValue ?? "", forKey: "target")
    }

    private func apply(_ selection: MenuBarController.Selection) {
        save(selection)
        switchTask?.cancel()
        switchTask = Task { await switchTo(selection) }
    }

    private func label(_ s: MenuBarController.Selection) -> String {
        switch CaptionMode.resolve(source: s.source, target: s.target) {
        case .transcribe: "\(s.source.displayName) captions"
        case .translate(let t): "\(s.source.displayName) → \(t.displayName)"
        }
    }

    // MARK: - Pipeline lifecycle

    private func switchTo(_ selection: MenuBarController.Selection) async {
        guard selection.enabled else {
            await stopPipeline()
            model.status = nil
            model.state = .empty
            menu.setStatus("Captions off")
            return
        }
        if running == selection, pipeline != nil { return }
        menu.setStatus("Preparing \(label(selection))…", busy: true)
        if pipeline == nil { model.status = "Preparing \(label(selection))…" }
        do {
            let mode = CaptionMode.resolve(source: selection.source, target: selection.target)
            let speech = try await speechEngine(for: selection.source)
            let vad = try await loadedVAD()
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

            let model = self.model
            let menu = self.menu
            let capture = SystemAudioCapture { event in
                Task { @MainActor in AppController.handle(event, model: model, menu: menu) }
            }
            let p = PipelineCoordinator(
                config: .init(source: selection.source, mode: mode), audio: capture, speech: speech, vad: vad,
                plan: plan,
                onCaption: { state in await MainActor.run { model.state = state } },
                onEvent: { [log] event in
                    if case .error(let e) = event { log.error("\(e, privacy: .public)") }
                })
            try await p.start()
            pipeline = p
            running = selection
            model.status = nil
            menu.setStatus("Listening: \(label(selection))")
            log.info("pipeline running: \(self.label(selection), privacy: .public)")
        } catch {
            log.error("switch failed: \(String(describing: error), privacy: .public)")
            model.status = nil
            menu.setStatus("Error: \(error)")
        }
    }

    private func stopPipeline() async {
        let p = pipeline
        pipeline = nil
        running = nil
        await p?.stop()
    }

    private func speechEngine(for source: Language) async throws -> any SpeechEngine {
        if let e = speechEngines[source] { return e }
        let e = try factory.speechEngine(for: source)
        try await e.load()
        try await e.warmUp()
        speechEngines[source] = e
        return e
    }

    private func loadedVAD() async throws -> any VoiceActivityDetector {
        if let vad { return vad }
        let v = factory.vad()
        try await v.load()
        vad = v
        return v
    }

    private static func handle(_ event: SystemAudioCapture.Event, model: CaptionModel, menu: MenuBarController) {
        switch event {
        case .silentWhilePlaying:
            model.status =
                "No sound captured. Allow LocalSoundSubtitles in System Settings › Privacy & Security › Screen & System Audio Recording."
        case .recovered:
            model.status = nil
        case .failed(let e):
            menu.setStatus("Capture error: \(e)")
        default:
            break
        }
    }
}
