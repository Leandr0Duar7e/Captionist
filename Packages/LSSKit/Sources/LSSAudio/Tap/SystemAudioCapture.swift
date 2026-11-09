import AudioToolbox
import CoreAudio
import Foundation
import LSSCore
import os

/// Captures all system audio through a Core Audio global process tap (D-13, ARCHITECTURE §1).
///
/// tap → private aggregate device → IOProc (memcpy into the ring) → pump task
/// (downmix + resample to 16 kHz) → AsyncStream. A watchdog rebuilds everything when callbacks
/// stop, and reports digital silence while another app is playing.
public final class SystemAudioCapture: AudioSource, @unchecked Sendable {
    public enum Event: Sendable, Equatable {
        case started(sampleRate: Double, channels: Int)
        case rebuilt(reason: String)
        case silentWhilePlaying
        case recovered
        case backlogDropped(seconds: Double)
        case level(rms: Float)
        case failed(String)
    }

    private let log = Logger(subsystem: "lss", category: "capture")
    private let control = DispatchQueue(label: "lss.capture.control", qos: .userInitiated)
    private let ioQueue = DispatchQueue(label: "lss.capture.io", qos: .userInteractive)
    private let ring = SPSCRing(capacity: 48_000 * 2 * 8)  // 8 s of 48 kHz stereo
    private let onEvent: @Sendable (Event) -> Void

    // Guarded by `control`.
    private var tapID = AudioObjectID(kAudioObjectUnknown)
    private var aggregateID = AudioObjectID(kAudioObjectUnknown)
    private var procID: AudioDeviceIOProcID?
    private var listenedDevice = AudioObjectID(kAudioObjectUnknown)
    private var running = false

    // Read by the pump; written under `formatLock`.
    private let formatLock = NSLock()
    /// Real sound was captured at least once in this app run, so permission is granted; later
    /// zeros (a paused video, a language switch while paused) are silence, not a permission problem.
    /// Side effect: a permission revoked mid-run is not reported (the menu icon still shows capture on).
    private static let heardAudio = OSAllocatedUnfairLock(initialState: false)
    private var format: (rate: Double, channels: Int, generation: Int) = (48_000, 2, 0)

    private var pumpTask: Task<Void, Never>?
    private var continuation: AsyncStream<[Float]>.Continuation?
    private var ownProcess: AudioObjectID?

    public init(onEvent: @escaping @Sendable (Event) -> Void = { _ in }) {
        self.onEvent = onEvent
    }

    public func start() async throws -> AsyncStream<[Float]> {
        // About 3 s of 10 ms blocks; older blocks are dropped if the consumer falls behind (RT-02).
        let (stream, cont) = AsyncStream.makeStream(of: [Float].self, bufferingPolicy: .bufferingNewest(300))
        continuation = cont
        ownProcess = CoreAudioQuery.processObject(pid: getpid())
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            control.async {
                do {
                    try self.build()
                    self.installListeners()
                    self.running = true
                    c.resume()
                } catch {
                    c.resume(throwing: error)
                }
            }
        }
        pumpTask = Task.detached(priority: .high) { [weak self] in await self?.pump() }
        return stream
    }

    public func stop() async {
        pumpTask?.cancel()
        pumpTask = nil
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            control.async {
                self.running = false
                self.removeListeners()
                self.teardown()
                c.resume()
            }
        }
        continuation?.finish()
        continuation = nil
    }

    // MARK: - Build / teardown (control queue)

    private func build() throws {
        // S7: never tap our own output; fail closed if our process object can't be found.
        guard let own = ownProcess ?? CoreAudioQuery.processObject(pid: getpid()) else {
            throw CoreAudioError(status: -1, what: "own process lookup")
        }
        ownProcess = own
        let tapDesc = CATapDescription(stereoGlobalTapButExcludeProcesses: [own])
        tapDesc.uuid = UUID()
        tapDesc.muteBehavior = .unmuted
        tapDesc.isPrivate = true
        var tap = AudioObjectID(kAudioObjectUnknown)
        try check(AudioHardwareCreateProcessTap(tapDesc, &tap), "AudioHardwareCreateProcessTap")
        tapID = tap

        let asbd = try getProperty(tap, kAudioTapPropertyFormat, AudioStreamBasicDescription())
        let interleaved = (asbd.mFormatFlags & kAudioFormatFlagIsNonInterleaved) == 0
        let channels = interleaved ? Int(asbd.mChannelsPerFrame) : 1

        let output = try CoreAudioQuery.defaultOutputDevice()
        let outputUID = try CoreAudioQuery.deviceUID(output)
        let desc: [String: Any] = [
            kAudioAggregateDeviceNameKey: "LocalSoundSubtitles Tap",
            kAudioAggregateDeviceUIDKey: UUID().uuidString,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceMainSubDeviceKey: outputUID,
            kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: outputUID]],
            kAudioAggregateDeviceTapListKey: [
                [
                    kAudioSubTapDriftCompensationKey: true,
                    kAudioSubTapUIDKey: tapDesc.uuid.uuidString,
                ]
            ],
        ]
        var agg = AudioObjectID(kAudioObjectUnknown)
        try check(AudioHardwareCreateAggregateDevice(desc as CFDictionary, &agg), "AudioHardwareCreateAggregateDevice")
        aggregateID = agg

        formatLock.withLock { format = (asbd.mSampleRate, channels, format.generation + 1) }
        ring.skip(keepingNewest: 0)

        let ring = self.ring
        var proc: AudioDeviceIOProcID?
        try check(
            AudioDeviceCreateIOProcIDWithBlock(&proc, agg, ioQueue) { _, inData, _, _, _ in
                // Real-time: memcpy only (RT-01).
                let list = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: inData))
                guard let buf = list.first, let data = buf.mData else { return }
                ring.write(
                    data.assumingMemoryBound(to: Float.self), count: Int(buf.mDataByteSize) / MemoryLayout<Float>.size)
            }, "AudioDeviceCreateIOProcIDWithBlock")
        procID = proc
        try check(AudioDeviceStart(agg, proc), "AudioDeviceStart")
        listenedDevice = output
        log.info(
            "capture started: \(asbd.mSampleRate, privacy: .public) Hz, \(channels, privacy: .public) ch, output \(outputUID, privacy: .public)"
        )
        onEvent(.started(sampleRate: asbd.mSampleRate, channels: channels))
    }

    private func teardown() {
        if aggregateID != kAudioObjectUnknown, let procID {
            AudioDeviceStop(aggregateID, procID)
            AudioDeviceDestroyIOProcID(aggregateID, procID)
        }
        procID = nil
        if aggregateID != kAudioObjectUnknown { AudioHardwareDestroyAggregateDevice(aggregateID) }
        aggregateID = AudioObjectID(kAudioObjectUnknown)
        if tapID != kAudioObjectUnknown { AudioHardwareDestroyProcessTap(tapID) }
        tapID = AudioObjectID(kAudioObjectUnknown)
    }

    private func rebuild(reason: String) {
        control.async {
            guard self.running else { return }
            self.log.notice("rebuilding capture: \(reason, privacy: .public)")
            self.removeListeners()
            self.teardown()
            do {
                try self.build()
                self.installListeners()
                self.onEvent(.rebuilt(reason: reason))
            } catch {
                self.log.error("rebuild failed: \(String(describing: error), privacy: .public)")
                self.onEvent(.failed("\(error)"))
            }
        }
    }

    // MARK: - Listeners (default output change, sample-rate change → rebuild; CAP-02, CAP-07)

    private lazy var defaultDeviceListener: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
        self?.rebuild(reason: "default output changed")
    }
    private lazy var rateListener: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
        self?.rebuild(reason: "sample rate changed")
    }

    private func installListeners() {
        var a = address(kAudioHardwarePropertyDefaultSystemOutputDevice)
        AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &a, control, defaultDeviceListener)
        var r = address(kAudioDevicePropertyNominalSampleRate)
        AudioObjectAddPropertyListenerBlock(listenedDevice, &r, control, rateListener)
    }

    private func removeListeners() {
        var a = address(kAudioHardwarePropertyDefaultSystemOutputDevice)
        AudioObjectRemovePropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject), &a, control, defaultDeviceListener)
        if listenedDevice != kAudioObjectUnknown {
            var r = address(kAudioDevicePropertyNominalSampleRate)
            AudioObjectRemovePropertyListenerBlock(listenedDevice, &r, control, rateListener)
        }
    }

    // MARK: - Pump

    private func pump() async {
        var watchdog = CaptureWatchdog(heardAudio: Self.heardAudio.withLock { $0 })
        var resampler: Resampler?
        var generation = -1
        let started = ContinuousClock.now
        var lastCheck = started
        var playing = false
        var lastPlayingCheck = started
        var nonZeroRecently = false
        var levelAccum: [Float] = []

        while !Task.isCancelled {
            let fmt = formatLock.withLock { format }
            if fmt.generation != generation {
                resampler = Resampler(inputRate: fmt.rate, channels: fmt.channels)
                generation = fmt.generation
            }
            // Backlog cap: if more than 3 s is waiting, jump to the newest 1.5 s (RT-02).
            let perSecond = Int(fmt.rate) * fmt.channels
            if ring.available > perSecond * 3 {
                let dropped = ring.skip(keepingNewest: perSecond * 3 / 2)
                onEvent(.backlogDropped(seconds: Double(dropped) / Double(perSecond)))
            }
            let raw = ring.read()
            if !raw.isEmpty, let resampler {
                if raw.contains(where: { $0 != 0 }) { nonZeroRecently = true }
                let out = resampler.process(interleaved: raw)
                if !out.isEmpty {
                    continuation?.yield(out)
                    levelAccum += out
                    if levelAccum.count >= 16_000 {
                        onEvent(.level(rms: Resampler.rms(levelAccum)))
                        levelAccum.removeAll(keepingCapacity: true)
                    }
                }
            }
            let now = ContinuousClock.now
            if now - lastCheck >= .milliseconds(250) {
                if now - lastPlayingCheck >= .seconds(1) {
                    playing = CoreAudioQuery.somethingIsPlaying(excluding: ownProcess)
                    lastPlayingCheck = now
                }
                let action = watchdog.tick(
                    now: (now - started).seconds, written: ring.totalWritten,
                    nonZero: nonZeroRecently, somethingPlaying: playing)
                if nonZeroRecently { Self.heardAudio.withLock { $0 = true } }
                nonZeroRecently = false
                lastCheck = now
                switch action {
                case .rebuild: rebuild(reason: "no callbacks for 3 s")
                case .reportSilent: onEvent(.silentWhilePlaying)
                case .recovered: onEvent(.recovered)
                case .none: break
                }
            }
            try? await Task.sleep(for: .milliseconds(10))
        }
    }
}
