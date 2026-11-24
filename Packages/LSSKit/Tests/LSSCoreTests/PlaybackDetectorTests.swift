import Testing

@testable import LSSCore

@Suite("WP8: video offer rules")
struct PlaybackDetectorTests {
    @Test("Offers a browser once, after 3 s of playback, mapping helpers to the browser")
    func offerOnce() {
        var d = PlaybackDetector()
        let chrome = [(pid: Int32(42), bundleID: "com.google.Chrome.helper")]
        #expect(d.update(running: chrome, now: 0, never: []) == nil)
        #expect(d.update(running: chrome, now: 2.9, never: []) == nil)
        let o = d.update(running: chrome, now: 3.0, never: [])
        #expect(o?.appName == "Chrome" && o?.appBundleID == "com.google.Chrome")
        #expect(d.update(running: chrome, now: 10, never: []) == nil)
    }

    @Test("Never offers call or music apps, or apps the user said Never for")
    func neverOffers() {
        var d = PlaybackDetector()
        for b in ["us.zoom.xos", "com.apple.FaceTime", "com.spotify.client", "com.apple.Music"] {
            _ = d.update(running: [(pid: 1, bundleID: b)], now: 0, never: [])
            #expect(d.update(running: [(pid: 1, bundleID: b)], now: 5, never: []) == nil)
        }
        let safari = [(pid: Int32(7), bundleID: "com.apple.WebKit.GPU")]
        _ = d.update(running: safari, now: 0, never: ["com.apple.Safari"])
        #expect(d.update(running: safari, now: 5, never: ["com.apple.Safari"]) == nil)
    }

    @Test("A process that stops and plays again can be offered again")
    func again() {
        var d = PlaybackDetector()
        let vlc = [(pid: Int32(9), bundleID: "org.videolan.vlc")]
        _ = d.update(running: vlc, now: 0, never: [])
        #expect(d.update(running: vlc, now: 3, never: []) != nil)
        _ = d.update(running: [], now: 4, never: [])
        _ = d.update(running: vlc, now: 5, never: [])
        #expect(d.update(running: vlc, now: 8, never: []) != nil)
    }

    @Test("Clicks in the first 0.6 s after the offer appears are ignored")
    func clickGuard() {
        #expect(!OfferClickGuard.accepts(shownAt: 100, now: 100.2))
        #expect(!OfferClickGuard.accepts(shownAt: 100, now: 100.59))
        #expect(OfferClickGuard.accepts(shownAt: 100, now: 100.61))
    }
}
