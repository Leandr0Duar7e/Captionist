import CoreAudio
import Foundation

/// Which processes are sending audio to an output right now (v0.5 video detection, research/21).
/// Reads only Core Audio's process list, `IsRunningOutput`, the bundle ID and the PID: no window
/// titles, no content (security-check 11-18). Our own process is excluded.
public enum PlaybackMonitor {
    /// `includeUnbundled` (diagnostics): also command-line tools, as "(no bundle)".
    public static func runningOutput(includeUnbundled: Bool = false) -> [(pid: Int32, bundleID: String)] {
        let own = ProcessInfo.processInfo.processIdentifier
        return CoreAudioQuery.processObjects().compactMap { obj in
            guard ((try? getProperty(obj, kAudioProcessPropertyIsRunningOutput, UInt32(0))) ?? 0) != 0,
                let pid = try? getProperty(obj, kAudioProcessPropertyPID, pid_t(0)), pid != own,
                case let bundle = bundleID(obj) ?? "", !bundle.isEmpty || includeUnbundled
            else { return nil }
            return (pid, bundle.isEmpty ? "(no bundle)" : bundle)
        }
    }

    static func bundleID(_ obj: AudioObjectID) -> String? {
        var addr = address(kAudioProcessPropertyBundleID)
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(obj, &addr, 0, nil, &size, &value) == noErr, let value else { return nil }
        return value.takeRetainedValue() as String
    }
}
