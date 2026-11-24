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
    /// The real error is kept: a missing catalogue and a broken one read differently.
    private let factory: Result<EngineFactory, any Error>

    private var pipeline: PipelineCoordinator?
    private var switchTask: Task<Void, Never>?
    /// Waits for a burst of output-device changes to settle before re-routing (see `captureEvent`).
    private var rerouteTask: Task<Void, Never>?
    private var speechEngines: [Language: any SpeechEngine] = [:]
    private var vad: (any VoiceActivityDetector)?
    private var running: MenuBarController.Selection?
    private var gate: CaptureGate
    private var systemEvents: SystemEventsMonitor?
    // v0.5 video offer (WP8): in memory only, except the apps the user chose "Never" for.
    private var detector = PlaybackDetector()
    private let offerPanel = OfferPanel()
    private var pollTimer: Timer?
    private var screenLocked = false
    // v0.5 WP11: countdown while the delay fills, and cutting the sound when the player pauses.
    private var capture: SystemAudioCapture?
    private var countdownTask: Task<Void, Never>?
    private var polls = 0

    init() {
        factory = Result { try EngineFactory() }
        model.fontSize = UserDefaults.standard.object(forKey: SettingsKey.fontSize) as? Double ?? 30
        panel = SubtitlePanel(model: model)
        menu = MenuBarController(selection: Self.loadSelection(), fontSize: model.fontSize)
        gate = CaptureGate(userEnabled: menu.selection.enabled)
        menu.onChange = { [weak self] sel in self?.apply(sel) }
        menu.onQuit = { NSApp.terminate(nil) }
        menu.onFontSize = { [model] size in
            model.fontSize = size
            UserDefaults.standard.set(size, forKey: SettingsKey.fontSize)
        }
    }

    func start() {
        // A previous run that ended with the delay device selected would leave the Mac silent.
        OutputRouter.recoverAtLaunch()
        menu.driverInstalled = OutputRouter.isDriverInstalled
        panel.orderFrontRegardless()
        // S8: pause on lock, sleep and fast user switch.
        systemEvents = SystemEventsMonitor { [weak self] reason, active in self?.systemChanged(reason, active) }
        // Power-off: restore the output first, then let the normal quit path run.
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.willPowerOffNotification, object: nil, queue: .main
        ) { _ in OutputRouter.restore() }
        pollTimer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.poll() }
        }
        apply(menu.selection)
        // UI check: `open LocalSoundSubtitles.app --args --show-panel` opens the menu-bar panel.
        if CommandLine.arguments.contains("--show-panel") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [menu] in menu.showPanel() }
        }
    }

    // MARK: - Video offer (WP8)

    private func poll() {
        polls += 1
        if pipeline == nil, polls % 4 == 0 { pollPlayback() }
    }

    /// The player paused (user test 11-22): the capture turns to digital silence, so the sound still
    /// waiting in the 5 s delay is the show's next 5 s. Cut it at once, drop its subtitles, and count
    /// down on the overlay without sound. Sound back (resume): count down the refill.
    /// Trade-off: true digital silence of ≥ 0.4 s inside a film also cuts up to 5 s (rare: produced
    /// audio has room tone, not exact zeros).
    private var noticeTask: Task<Void, Never>?

    private func inputSilence(_ silent: Bool) {
        guard pipeline != nil else { return }
        noticeTask?.cancel()
        if silent {
            capture?.cutDelayedSound()
            if let p = pipeline { Task { await p.cutPendingSound() } }
            countdownTask?.cancel()
            model.state = .empty
            log.info("paused: delayed sound cut")
            noticeTask = countdown("Stopped") { [model] in model.pausedNote = "Paused" }
        } else if model.pausedNote != nil || model.countdownLabel == "Stopped" {
            model.pausedNote = nil
            startCountdown()  // the resumed sound is heard after the delay refills
        }
    }

    /// 5-4-3-2-1 while the delay line fills: the first delayed sound is heard when it ends.
    private func startCountdown() {
        countdownTask?.cancel()
        countdownTask = countdown("Sound and captions start in a moment") {}
    }

    /// The overlay's 5-4-3-2-1 (the delay length), then `done`. Cancelling the task stops it.
    private func countdown(_ label: String, then done: @escaping @MainActor () -> Void) -> Task<Void, Never> {
        let seconds = Int(HeadStart.delaySeconds.rounded())
        return Task { [model] in
            model.countdownLabel = label
            for n in stride(from: seconds, to: 0, by: -1) {
                model.countdown = n
                try? await Task.sleep(for: .seconds(1))
                if Task.isCancelled { return }
            }
            model.countdown = nil
            done()
        }
    }

    private func clearOverlayExtras() {
        noticeTask?.cancel()
        countdownTask?.cancel()
        model.countdown = nil
        model.pausedNote = nil
    }

    private func pollPlayback() {
        let d = UserDefaults.standard
        let wanted = d.object(forKey: SettingsKey.offerOnVideo) as? Bool ?? true
        // Offer only while captions are off, never while locked or asleep (S8), and never for call apps.
        guard wanted, !menu.selection.enabled, !screenLocked, !gate.systemBlocked else {
            detector.reset()
            return
        }
        let never = Set(d.stringArray(forKey: SettingsKey.neverOfferApps) ?? [])
        guard let offer = detector.update(running: PlaybackMonitor.runningOutput(), now: uptime, never: never)
        else { return }
        log.info("video offer shown")  // S7: no app name or content in logs
        offerPanel.offer(appName: offer.appName) { [weak self] choice in
            guard let self else { return }
            switch choice {
            case .turnOn: self.menu.setEnabled(true)
            case .notNow: break
            case .never:
                var list = d.stringArray(forKey: SettingsKey.neverOfferApps) ?? []
                if !list.contains(offer.appBundleID) { list.append(offer.appBundleID) }
                d.set(list, forKey: SettingsKey.neverOfferApps)
            }
        }
    }

    private var uptime: Double { ProcessInfo.processInfo.systemUptime }

    private func systemChanged(_ reason: CaptureGate.SystemReason, _ active: Bool) {
        log.info("system \(reason.rawValue, privacy: .public) = \(active, privacy: .public)")
        if reason == .screenLocked || reason == .sessionInactive { screenLocked = active }
        if active { offerPanel.dismiss() }
        // v0.5 (user, 11-18): sleep turns captions off; the video offer brings them back.
        if reason == .asleep, active, menu.selection.enabled {
            menu.setEnabled(false)
        }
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
        let source = d.string(forKey: SettingsKey.source).flatMap(Language.init(rawValue:)) ?? .english
        let target: Language? =
            d.object(forKey: SettingsKey.target) == nil
            ? .portuguesePT : d.string(forKey: SettingsKey.target).flatMap(Language.init(rawValue:))
        return .init(enabled: d.object(forKey: SettingsKey.enabled) as? Bool ?? true, source: source, target: target)
    }

    private func save(_ s: MenuBarController.Selection) {
        let d = UserDefaults.standard
        d.set(s.enabled, forKey: SettingsKey.enabled)
        d.set(s.source.rawValue, forKey: SettingsKey.source)
        d.set(s.target?.rawValue ?? "", forKey: SettingsKey.target)
    }

    private func apply(_ selection: MenuBarController.Selection) {
        save(selection)
        gate.setUser(selection.enabled)
        switchTask?.cancel()
        switchTask = Task { await switchTo(selection) }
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
        // v0.5: no instant mode. Captions always delay the sound, so the driver is required.
        menu.driverInstalled = OutputRouter.isDriverInstalled
        guard OutputRouter.isDriverInstalled else {
            await stopPipeline()
            OutputRouter.restore()
            model.status = nil
            model.state = .empty
            menu.setStatus("Audio driver not installed", icon: .error)
            return
        }
        menu.setStatus("Preparing \(selection.label)…", icon: .preparing)
        if pipeline == nil { model.status = "Preparing \(selection.label)…" }
        do {
            let factory = try self.factory.get()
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
                plan = try await factory.preparedPlan(from: selection.source, to: target)
            }
            if Task.isCancelled { return }
            await stopPipeline()
            await speech.reset()
            await vad.reset()

            // Route the output through the delay device; the capture plays the sound to the real
            // device HeadStart.delaySeconds later (D-34, v0.5: always on while captions are on).
            let playback = SystemAudioCapture.Playback(realDeviceUID: try OutputRouter.enable())
            let capture = SystemAudioCapture(playback: playback) { [weak self] event in
                Task { @MainActor in self?.captureEvent(event) }
            }
            var config = PipelineCoordinator.Configuration(source: selection.source, mode: mode)
            config.playbackDelay = playback.delay
            let p = PipelineCoordinator(
                config: config, audio: capture, speech: speech, vad: vad,
                plan: plan,
                onCaption: { [model] state in await MainActor.run { model.state = state } },
                onEvent: { [log, weak self] event in
                    // S7: error text may contain transcript words.
                    if case .error(let e) = event {
                        log.error("pipeline error: \(e, privacy: .private)")
                        Task { @MainActor in self?.pipelineError() }
                    }
                    if case .asr = event { Task { @MainActor in self?.errorStreak = 0 } }
                    if case .digitalSilence(let silent) = event {
                        Task { @MainActor in self?.inputSilence(silent) }
                    }
                })
            try await p.start()
            pipeline = p
            self.capture = capture
            clearOverlayExtras()
            startCountdown()
            running = selection
            model.status = nil
            menu.setStatus("Listening: \(selection.label)", icon: .capturing)
            log.info("pipeline running: \(selection.label, privacy: .public)")
        } catch let failure as ModelIntegrity.Failure {
            // Log only the model id; the file path stays private (S7).
            log.error(
                "model check failed: \(failure.model, privacy: .public) \(failure.description, privacy: .private)")
            model.status = "Model check failed (\(failure.model)). Re-run scripts/setup-models.sh."
            menu.setStatus("Error: model check failed (\(failure.model))", icon: .error)
        } catch {
            log.error("switch failed: \(String(describing: error), privacy: .private)")
            model.status = nil
            menu.setStatus("Error: \(error.localizedDescription)", icon: .error)
        }
    }

    /// Errors are logged privately; after several in a row the menu says so, instead of captions
    /// silently stopping.
    private var errorStreak = 0

    private func pipelineError() {
        errorStreak += 1
        if errorStreak == 5, let s = running {
            menu.setStatus("Error: speech or translation keeps failing (\(s.label))", icon: .error)
        }
    }

    private func stopPipeline() async {
        let p = pipeline
        pipeline = nil
        capture = nil
        clearOverlayExtras()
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
        // The user picked another sound output while captions were on: follow it, i.e. route through
        // the delay device again with the newly chosen device as the real output.
        // Bluetooth headphones connecting change the default output, input and device list several
        // times within a second: wait until it settles, then re-route once (user test 11-24).
        if case .defaultOutputChanged = event {
            guard running != nil else { return }
            rerouteTask?.cancel()
            rerouteTask = Task {
                try? await Task.sleep(for: .seconds(1))
                guard !Task.isCancelled, running != nil, !OutputRouter.isActive else { return }
                log.info("output changed by the user: re-routing through the delay device")
                switchTask?.cancel()
                switchTask = Task {
                    await stopPipeline()
                    await switchTo(menu.selection)
                }
            }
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
