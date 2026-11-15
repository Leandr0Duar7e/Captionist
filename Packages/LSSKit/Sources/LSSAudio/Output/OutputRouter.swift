import CoreAudio
import Foundation

/// Head-start mode (D-34): the Mac's sound output goes to the "LocalSoundSubtitles Delay" virtual
/// device, which reports a 1.5 s presentation latency so video players hold their picture back.
/// The capture plays the sound to the real device 1.5 s later (`SystemAudioCapture`).
public enum HeadStart {
    /// Must match Driver/LSSDelay (kDevice_UID and kDevice_DelaySeconds).
    public static let delayDeviceUID = "LocalSoundSubtitlesDelay_UID"
    public static let delaySeconds = 1.5
}

/// Switches the default output to the delay device and back. The previous device is saved so it
/// can be restored on every exit path: mode off, pause (S8), quit, and the next launch after a crash.
/// Only the default output moves; alerts and system sounds stay on the real device.
public enum OutputRouter {
    static let previousKey = "headStartPreviousOutputUID"

    public enum RouterError: Error, CustomStringConvertible {
        case driverMissing, noRealDevice
        case setFailed(OSStatus)
        public var description: String {
            switch self {
            case .driverMissing: "the head-start audio driver is not installed"
            case .noRealDevice: "no speakers or headphones found"
            case .setFailed(let s): "could not switch the sound output (\(s))"
            }
        }
    }

    public static var isDriverInstalled: Bool { device(uid: HeadStart.delayDeviceUID) != nil }

    /// True while the delay device is the default output.
    public static var isActive: Bool {
        guard let d = device(uid: HeadStart.delayDeviceUID) else { return false }
        return defaultOutput() == d
    }

    /// Routes the default output to the delay device. Returns the UID of the real device the
    /// sound must be played to. Copies the real device's volume so the level does not jump.
    public static func enable() throws -> String {
        guard let delay = device(uid: HeadStart.delayDeviceUID) else { throw RouterError.driverMissing }
        let current = defaultOutput()
        let realUID: String
        if let current, current != delay, let uid = uid(of: current) {
            realUID = uid
            UserDefaults.standard.set(uid, forKey: previousKey)
        } else if let saved = UserDefaults.standard.string(forKey: previousKey), isRealOutput(saved) {
            realUID = saved
        } else if let builtIn = builtInSpeakersUID() {
            realUID = builtIn
            UserDefaults.standard.set(builtIn, forKey: previousKey)
        } else {
            throw RouterError.noRealDevice
        }
        if let real = device(uid: realUID) {
            setVolume(delay, volume(real) ?? 0.5)
            setMute(delay, false)
        }
        if current != delay { try setDefaultOutput(delay) }
        return realUID
    }

    /// Puts the previous output back if the delay device is still the default. Safe to call any time.
    public static func restore() {
        defer { UserDefaults.standard.removeObject(forKey: previousKey) }
        guard isActive else { return }
        // The saved UID is in UserDefaults (writable by any process of this user): use it only if it
        // is a real output device, never the delay device itself.
        let saved = UserDefaults.standard.string(forKey: previousKey).flatMap {
            isRealOutput($0) ? device(uid: $0) : nil
        }
        if let target = saved ?? builtInSpeakersUID().flatMap({ device(uid: $0) }) {
            try? setDefaultOutput(target)
        }
    }

    /// At launch: if a previous run ended (crash, force quit) with the delay device still selected,
    /// the user would hear nothing. Put the previous output back.
    public static func recoverAtLaunch() {
        if isActive || UserDefaults.standard.string(forKey: previousKey) != nil { restore() }
    }

    // MARK: - Core Audio helpers

    static func defaultOutput() -> AudioObjectID? {
        let d = try? getProperty(
            AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDefaultOutputDevice,
            AudioObjectID(kAudioObjectUnknown))
        return d == kAudioObjectUnknown ? nil : d
    }

    static func setDefaultOutput(_ device: AudioObjectID) throws {
        var addr = address(kAudioHardwarePropertyDefaultOutputDevice)
        var d = device
        let status = AudioObjectSetPropertyData(
            AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, UInt32(MemoryLayout<AudioObjectID>.size), &d)
        if status != noErr { throw RouterError.setFailed(status) }
    }

    static func device(uid: String) -> AudioObjectID? {
        var addr = address(kAudioHardwarePropertyTranslateUIDToDevice)
        var cfUID = uid as CFString
        var device = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        let status = withUnsafeMutablePointer(to: &cfUID) {
            AudioObjectGetPropertyData(
                AudioObjectID(kAudioObjectSystemObject), &addr, UInt32(MemoryLayout<CFString>.size), $0, &size,
                &device)
        }
        return status == noErr && device != kAudioObjectUnknown ? device : nil
    }

    static func uid(of device: AudioObjectID) -> String? { try? CoreAudioQuery.deviceUID(device) }

    /// A connected device with output streams that is not the delay device.
    static func isRealOutput(_ uid: String) -> Bool {
        guard uid != HeadStart.delayDeviceUID, let d = device(uid: uid) else { return false }
        var addr = address(kAudioDevicePropertyStreams, scope: kAudioObjectPropertyScopeOutput)
        var size: UInt32 = 0
        return AudioObjectGetPropertyDataSize(d, &addr, 0, nil, &size) == noErr && size > 0
    }

    static func builtInSpeakersUID() -> String? {
        device(uid: "BuiltInSpeakerDevice") != nil ? "BuiltInSpeakerDevice" : nil
    }

    static func volume(_ device: AudioObjectID) -> Float32? {
        for element in [kAudioObjectPropertyElementMain, 1] {
            var addr = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyVolumeScalar, mScope: kAudioObjectPropertyScopeOutput,
                mElement: element)
            guard AudioObjectHasProperty(device, &addr) else { continue }
            var v: Float32 = 0
            var size = UInt32(MemoryLayout<Float32>.size)
            if AudioObjectGetPropertyData(device, &addr, 0, nil, &size, &v) == noErr { return v }
        }
        return nil
    }

    /// Sets the main volume, or each stereo channel's when the device has no main control.
    static func setVolume(_ device: AudioObjectID, _ value: Float32) {
        for element in [kAudioObjectPropertyElementMain, 1, 2] {
            var addr = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyVolumeScalar, mScope: kAudioObjectPropertyScopeOutput,
                mElement: element)
            var settable: DarwinBoolean = false
            guard AudioObjectHasProperty(device, &addr),
                AudioObjectIsPropertySettable(device, &addr, &settable) == noErr, settable.boolValue
            else { continue }
            var v = value
            AudioObjectSetPropertyData(device, &addr, 0, nil, UInt32(MemoryLayout<Float32>.size), &v)
            if element == kAudioObjectPropertyElementMain { return }
        }
    }

    static func setMute(_ device: AudioObjectID, _ muted: Bool) {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyMute, mScope: kAudioObjectPropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain)
        var v: UInt32 = muted ? 1 : 0
        AudioObjectSetPropertyData(device, &addr, 0, nil, UInt32(MemoryLayout<UInt32>.size), &v)
    }

    /// The volume keys act on the delay device while it is the default output. Mirror its volume
    /// onto the real device's own volume (so the level is applied once, as Background Music does) and
    /// return the playback gain: 0 when muted, else 1. Off the realtime thread.
    static func syncVolume(realUID: String) -> Float32 {
        guard let d = device(uid: HeadStart.delayDeviceUID) else { return 1 }
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyMute, mScope: kAudioObjectPropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain)
        var m: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        let muted = AudioObjectGetPropertyData(d, &addr, 0, nil, &size, &m) == noErr && m != 0
        if let real = device(uid: realUID), let want = volume(d), let have = volume(real), abs(want - have) > 0.004 {
            setVolume(real, want)
        }
        return muted ? 0 : 1
    }
}
