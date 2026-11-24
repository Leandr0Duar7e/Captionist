import Foundation

/// Decides when to offer captions because a video seems to be playing (v0.5, research/20 WP8,
/// research/21). Pure logic: the app feeds it which processes are sending audio to an output.
///
/// Security (security-check 11-18): only bundle IDs and PIDs are seen, kept in memory only. An offer
/// never starts anything by itself; the user must click. Call and music apps are never offered, and
/// each playing process is offered at most once.
public struct PlaybackDetector: Sendable {
    public struct Offer: Equatable, Sendable {
        public var pid: Int32
        /// The app the user knows (a browser helper maps to its browser).
        public var appBundleID: String
        public var appName: String
    }

    /// Output must run this long before an offer (skips notification sounds and short clips).
    public var minPlaying: Double = 3
    private var playingSince: [Int32: Double] = [:]
    private var offered: Set<Int32> = []

    public init() {}

    /// One poll: the processes currently running audio output. Returns a new offer, if any.
    public mutating func update(running: [(pid: Int32, bundleID: String)], now: Double, never: Set<String>)
        -> Offer?
    {
        let pids = Set(running.map(\.pid))
        playingSince = playingSince.filter { pids.contains($0.key) }
        offered.formIntersection(pids)  // a process that stops and plays again may be offered again
        var offer: Offer?
        for (pid, bundle) in running {
            guard let app = Self.videoApp(bundle), !never.contains(app.id) else { continue }
            let since = playingSince[pid] ?? now
            playingSince[pid] = since
            if offer == nil, now - since >= minPlaying, !offered.contains(pid) {
                offered.insert(pid)
                offer = Offer(pid: pid, appBundleID: app.id, appName: app.name)
            }
        }
        return offer
    }

    public mutating func reset() {
        playingSince = [:]
        offered = []
    }

    /// Browsers and video players (allow-list); everything else, including call and music apps, is nil.
    public static func videoApp(_ bundleID: String) -> (id: String, name: String)? {
        var id = bundleID
        // Helper processes play the audio for their browser.
        if let r = id.range(of: ".helper", options: [.caseInsensitive]) { id = String(id[..<r.lowerBound]) }
        if id == "com.apple.WebKit.GPU" || id == "com.apple.WebKit.WebContent" { id = "com.apple.Safari" }
        return videoApps[id].map { (id, $0) }
    }

    static let videoApps: [String: String] = [
        "com.apple.Safari": "Safari",
        "com.google.Chrome": "Chrome",
        "org.mozilla.firefox": "Firefox",
        "com.microsoft.edgemac": "Edge",
        "company.thebrowser.Browser": "Arc",
        "com.brave.Browser": "Brave",
        "com.operasoftware.Opera": "Opera",
        "com.vivaldi.Vivaldi": "Vivaldi",
        "com.apple.QuickTimePlayerX": "QuickTime Player",
        "com.apple.TV": "TV",
        "org.videolan.vlc": "VLC",
        "com.colliderli.iina": "IINA",
        "com.firecore.infuse": "Infuse",
        "tv.plex.desktop": "Plex",
    ]
}

/// Accidental-click guard for the video offer (security-check 11-18): the panel appears where people
/// click browser toolbars, so a click in flight as it appears must not start captions. Like macOS
/// security prompts, the accepting choices are ignored for `delay` s after the panel is shown.
public enum OfferClickGuard {
    public static let delay = 0.6

    /// True when an accepting click ("Turn On", "Never") at `now` should count.
    public static func accepts(shownAt: Double, now: Double) -> Bool { now - shownAt >= delay }
}
