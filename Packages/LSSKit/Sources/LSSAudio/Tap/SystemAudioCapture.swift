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
        /// Head-start mode: the user or macOS (e.g. Bluetooth headphones connecting) picked another
        /// default output. The capture does not rebuild itself; the owner re-routes through the delay
        /// device and starts a new capture, so one device change gives one rebuild.
        case defaultOutputChanged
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
    /// Head-start mode: the real device the delayed sound currently goes to.
    private var playingTo: String?
    /// The same, readable by the pump (volume follows the device actually playing).
    private let playingToShared = OSAllocatedUnfairLock<String?>(initialState: nil)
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

    /// Head-start mode (D-34): also play the captured sound to this real device, delayed.
    public struct Playback: Sendable, Equatable {
        public var realDeviceUID: String
        public var delay: Double
        public init(realDeviceUID: String, delay: Double = HeadStart.delaySeconds) {
            self.realDeviceUID = realDeviceUID
            self.delay = delay
        }
    }
    private let playback: Playback?
    /// The delay line of the current build (the IOProc keeps its own reference); the pump updates its gain.
    private let delayLine = OSAllocatedUnfairLock<DelayLine?>(initialState: nil)

    public init(playback: Playback? = nil, onEvent: @escaping @Sendable (Event) -> Void = { _ in }) {
        self.playback = playback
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

    /// The player paused: drop the delayed sound still waiting to be heard (v0.5 WP11).
    public func cutDelayedSound() { delayLine.withLock { $0?.cut() } }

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
        // Normal mode: tap only, no output sub-device. With the output device in the aggregate, the
        // tap is delivered on that device's clock and after its latency (Bluetooth: 241 ms after
        // render vs 58 ms tap-only, research/18 test 6).
        // Head-start mode: the real device is the aggregate's clock and output; Core Audio
        // drift-compensates the tap to it, and the same IOProc plays the sound delayed (D-34).
        let realUID = wantedPlaybackDevice()
        playingTo = realUID
        playingToShared.withLock { $0 = realUID }
        var desc: [String: Any] = [
            kAudioAggregateDeviceNameKey: "LocalSoundSubtitles Tap",
            kAudioAggregateDeviceUIDKey: UUID().uuidString,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceTapListKey: [
                [
                    kAudioSubTapDriftCompensationKey: true,
                    kAudioSubTapUIDKey: tapDesc.uuid.uuidString,
                ]
            ],
        ]
        if let realUID {
            desc[kAudioAggregateDeviceMainSubDeviceKey] = realUID
            desc[kAudioAggregateDeviceSubDeviceListKey] = [[kAudioSubDeviceUIDKey: realUID]]
        }
        var agg = AudioObjectID(kAudioObjectUnknown)
        try check(AudioHardwareCreateAggregateDevice(desc as CFDictionary, &agg), "AudioHardwareCreateAggregateDevice")
        aggregateID = agg

        // Input arrives at the aggregate's rate (the real device's in head-start mode).
        let aggRate = (try? getProperty(agg, kAudioDevicePropertyNominalSampleRate, Float64(0))) ?? 0
        let rate = aggRate > 0 ? aggRate : asbd.mSampleRate
        formatLock.withLock { format = (rate, channels, format.generation + 1) }
        ring.skip(keepingNewest: 0)

        let ring = self.ring
        let line: DelayLine? = playback.flatMap { p in
            realUID == nil ? nil : DelayLine(delay: p.delay, sampleRate: rate)
        }
        if let line, let realUID { line.setGain(OutputRouter.syncVolume(realUID: realUID)) }
        // Measured on the real device: the aggregate does not report a Bluetooth device's latency
        // (Bluetooth headphones: heard 315 ms late when using the aggregate's value).
        let realDevice = realUID.flatMap { OutputRouter.device(uid: $0) }
        let outLatency = line == nil ? 0 : Self.outputLatency(realDevice ?? agg, rate: rate)
        // The aggregate also applies the real device's latency to the tap input (Bluetooth: the tap
        // arrives ~240 ms after the player rendered it), so a frame was rendered `inLatency` before
        // its input timestamp. Without this, playback is late by that much (measured 1.81 s vs 1.5 s).
        // Plus ~40 ms the tap adds beyond what the aggregate reports (measured: speakers 59 vs 16 ms,
        // Bluetooth 241 vs 203 ms; research/18).
        let inLatency = line == nil ? 0 : Self.inputLatency(agg, rate: rate) + Self.tapExtraLatency
        delayLine.withLock { $0 = line }
        if line != nil {
            log.info(
                "head start: input latency \(Int(inLatency * 1000), privacy: .public) ms, output latency \(Int(outLatency * 1000), privacy: .public) ms at \(rate, privacy: .public) Hz"
            )
        }
        let ticks = Self.secondsPerHostTick
        var proc: AudioDeviceIOProcID?
        try check(
            AudioDeviceCreateIOProcIDWithBlock(&proc, agg, ioQueue) { _, inData, inTime, outData, outTime in
                // Real-time: copies only, no allocation or locks (RT-01).
                let list = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: inData))
                let outList = UnsafeMutableAudioBufferListPointer(outData)
                if line != nil {  // head start: start from silence, so any early return plays nothing
                    for b in outList { if let d = b.mData { memset(d, 0, Int(b.mDataByteSize)) } }
                }
                guard let buf = list.first, let data = buf.mData else { return }
                let samples = data.assumingMemoryBound(to: Float.self)
                ring.write(samples, count: Int(buf.mDataByteSize) / MemoryLayout<Float>.size)
                // Only with valid host times; the delay line is timed by them.
                guard let line else { return }
                guard inTime.pointee.mFlags.contains(.hostTimeValid), outTime.pointee.mFlags.contains(.hostTimeValid)
                else {
                    if let ob = outList.first {
                        line.noteUnplayable(
                            frames: Int(ob.mDataByteSize) / MemoryLayout<Float>.size / Int(max(ob.mNumberChannels, 1)))
                    }
                    return
                }
                let ch = Int(max(buf.mNumberChannels, 1))
                line.write(
                    samples, frames: Int(buf.mDataByteSize) / MemoryLayout<Float>.size / ch, channels: ch,
                    hostTime: Double(inTime.pointee.mHostTime) * ticks - inLatency)
                guard let ob = outList.first, let od = ob.mData else { return }
                let och = Int(max(ob.mNumberChannels, 1))
                line.read(
                    into: od.assumingMemoryBound(to: Float.self),
                    frames: Int(ob.mDataByteSize) / MemoryLayout<Float>.size / och, channels: och,
                    heardTime: Double(outTime.pointee.mHostTime) * ticks + outLatency)
            }, "AudioDeviceCreateIOProcIDWithBlock")
        procID = proc
        try check(AudioDeviceStart(agg, proc), "AudioDeviceStart")
        // The aggregate runs on the real device's clock in head-start mode: follow that device's rate.
        listenedDevice = realDevice ?? output
        log.info(
            "capture started: \(rate, privacy: .public) Hz, \(channels, privacy: .public) ch, output \(outputUID, privacy: .private), head start \(line != nil, privacy: .public)"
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
        delayLine.withLock { $0 = nil }  // S7: the delayed audio is freed (and zeroed) with it
    }

    /// When the output buffer is heard: device latency plus the first output stream's latency, in
    /// frames of the device's own rate.
    private static func outputLatency(_ device: AudioObjectID, rate: Double) -> Double {
        let deviceRate = (try? getProperty(device, kAudioDevicePropertyNominalSampleRate, Float64(0))) ?? 0
        let rate = deviceRate > 0 ? deviceRate : rate
        var addr = address(kAudioDevicePropertyLatency, scope: kAudioObjectPropertyScopeOutput)
        var lat: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        AudioObjectGetPropertyData(device, &addr, 0, nil, &size, &lat)
        var sAddr = address(kAudioDevicePropertyStreams, scope: kAudioObjectPropertyScopeOutput)
        var sSize: UInt32 = 0
        AudioObjectGetPropertyDataSize(device, &sAddr, 0, nil, &sSize)
        var streams = [AudioObjectID](repeating: 0, count: Int(sSize) / MemoryLayout<AudioObjectID>.size)
        AudioObjectGetPropertyData(device, &sAddr, 0, nil, &sSize, &streams)
        if let s = streams.first, let sl = try? getProperty(s, kAudioStreamPropertyLatency, UInt32(0)) { lat += sl }
        return Double(lat) / rate
    }

    /// How long before its input timestamp a tap frame was rendered: the aggregate's input latency,
    /// input safety offset and first input stream latency.
    private static func inputLatency(_ agg: AudioObjectID, rate: Double) -> Double {
        func u32(_ sel: AudioObjectPropertySelector, _ object: AudioObjectID) -> UInt32 {
            var a = address(sel, scope: kAudioObjectPropertyScopeInput)
            var v: UInt32 = 0
            var z = UInt32(MemoryLayout<UInt32>.size)
            AudioObjectGetPropertyData(object, &a, 0, nil, &z, &v)
            return v
        }
        var frames = u32(kAudioDevicePropertyLatency, agg) + u32(kAudioDevicePropertySafetyOffset, agg)
        var sAddr = address(kAudioDevicePropertyStreams, scope: kAudioObjectPropertyScopeInput)
        var sSize: UInt32 = 0
        AudioObjectGetPropertyDataSize(agg, &sAddr, 0, nil, &sSize)
        var streams = [AudioObjectID](repeating: 0, count: Int(sSize) / MemoryLayout<AudioObjectID>.size)
        AudioObjectGetPropertyData(agg, &sAddr, 0, nil, &sSize, &streams)
        if let s = streams.first, let sl = try? getProperty(s, kAudioStreamPropertyLatency, UInt32(0)) { frames += sl }
        return Double(frames) / rate
    }

    static let tapExtraLatency = 0.040

    private static let secondsPerHostTick: Double = {
        var tb = mach_timebase_info_data_t()
        mach_timebase_info(&tb)
        return Double(tb.numer) / Double(tb.denom) / 1e9
    }()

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
        guard let self else { return }
        // Head start: the owner re-routes and replaces this capture. Rebuilding here as well made two
        // rebuilds race on every Bluetooth connect (user test 11-24).
        if self.playback != nil {
            self.onEvent(.defaultOutputChanged)
        } else {
            self.rebuild(reason: "default output changed")
        }
    }
    private lazy var rateListener: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
        self?.rebuild(reason: "sample rate changed")
    }
    /// Head-start mode: headphones switched off or plugged back in. Play to the chosen device when it
    /// is there, else to the built-in speakers, so the sound never goes to a device that is gone.
    private lazy var devicesListener: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
        guard let self, self.playback != nil, self.wantedPlaybackDevice() != self.playingTo else { return }
        self.rebuild(reason: "playback device changed")
    }

    /// The chosen real device if it is connected, else the built-in speakers. nil in normal mode.
    private func wantedPlaybackDevice() -> String? {
        guard let playback else { return nil }
        return OutputRouter.isRealOutput(playback.realDeviceUID)
            ? playback.realDeviceUID : OutputRouter.builtInSpeakersUID()
    }

    private func installListeners() {
        var a = address(kAudioHardwarePropertyDefaultOutputDevice)
        AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &a, control, defaultDeviceListener)
        var r = address(kAudioDevicePropertyNominalSampleRate)
        AudioObjectAddPropertyListenerBlock(listenedDevice, &r, control, rateListener)
        if playback != nil {
            var d = address(kAudioHardwarePropertyDevices)
            AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &d, control, devicesListener)
        }
    }

    private func removeListeners() {
        var a = address(kAudioHardwarePropertyDefaultOutputDevice)
        AudioObjectRemovePropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject), &a, control, defaultDeviceListener)
        if listenedDevice != kAudioObjectUnknown {
            var r = address(kAudioDevicePropertyNominalSampleRate)
            AudioObjectRemovePropertyListenerBlock(listenedDevice, &r, control, rateListener)
        }
        if playback != nil {
            var d = address(kAudioHardwarePropertyDevices)
            AudioObjectRemovePropertyListenerBlock(
                AudioObjectID(kAudioObjectSystemObject), &d, control, devicesListener)
        }
    }

    // MARK: - Pump

    private func pump() async {
        var watchdog = CaptureWatchdog(heardAudio: Self.heardAudio.withLock { $0 })
        var playbackHealth = PlaybackHealth()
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
                // Head start: follow the delay device's volume and mute (the volume keys act on it).
                if let line = delayLine.withLock({ $0 }), let uid = playingToShared.withLock({ $0 }) {
                    line.setGain(OutputRouter.syncVolume(realUID: uid))
                    let h = line.health
                    if playbackHealth.tick(now: (now - started).seconds, read: h.read, missed: h.missed) {
                        log.notice(
                            "playback broken (read \(h.read, privacy: .public), missed \(h.missed, privacy: .public), offset \(h.offset, format: .fixed(precision: 2), privacy: .public) s)"
                        )
                        rebuild(reason: "playback broken")
                    }
                }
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
