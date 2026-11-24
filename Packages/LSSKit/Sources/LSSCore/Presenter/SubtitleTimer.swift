import Foundation

/// Professional subtitle timing for the quality mode (v0.5, research/20 WP7).
///
/// Each translation unit becomes one or more subtitles of at most 2 × 42 characters. A subtitle is
/// on from the moment its first word is heard, and off at its last word + `tail`, extended to the
/// reading time (`cps`), capped at `maxDuration`. Subtitles less than `chainGap` apart are chained
/// (the first stays up until the next one); a pause clears the screen. A subtitle never overlaps the
/// next one. A translation that is ready late shows from when it is ready, if any time is left.
/// All times are on the pipeline clock, already shifted to when the sound is heard.
public struct SubtitleTimer: Sendable {
    public struct Rules: Sendable {
        public var maxChars = 42
        public var maxLines = 2
        public var tail = 0.5
        /// Reading speed (characters per second, Netflix adult range 15–17).
        public var cps = 17.0
        public var minDuration = 0.833  // 5/6 s
        public var maxDuration = 7.0
        public var chainGap = 0.5
        /// Gap kept between consecutive subtitles (2 frames at 24 fps).
        public var minGap = 0.083
        public init() {}
    }

    /// One unit's worth of display: text and when its words are heard.
    public struct Piece: Equatable, Sendable {
        public var text: String
        public var start: Double
        public var end: Double
        public init(text: String, start: Double, end: Double) {
            self.text = text
            self.start = start
            self.end = end
        }
    }

    struct Event: Equatable {
        var text: String
        var start: Double
        var end: Double
        var ready: Double
    }

    public var rules = Rules()
    private var waiting: [Int: [Event]] = [:]
    private var nextIndex = 0
    private var events: [Event] = []

    public init() {}

    /// The display text for unit `index` (translation or transcript; empty = nothing to show), the
    /// heard times of its words, and when it became ready. Units are released in index order.
    public mutating func add(index: Int, text: String, start: Double, end: Double, now: Double) {
        let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let pieces = clean.isEmpty ? [] : split(Piece(text: clean, start: start, end: max(end, start)))
        waiting[index] = pieces.map { Event(text: $0.text, start: $0.start, end: $0.end, ready: now) }
        while let e = waiting.removeValue(forKey: nextIndex) {
            nextIndex += 1
            events += e
        }
        prune(now: now)
    }

    /// Skips a unit index that will never arrive (keeps later units flowing).
    public mutating func skip(index: Int, now: Double) {
        add(index: index, text: "", start: now, end: now, now: now)
    }

    public func state(now: Double) -> CaptionState {
        for i in events.indices.reversed() {
            let e = events[i]
            let on = max(e.start, e.ready)
            guard on <= now else { continue }
            if now < offTime(i), on < offTime(i) {
                return CaptionState(lines: CaptionLines.lines(e.text, maxChars: rules.maxChars))
            }
            return .empty  // the newest started subtitle is over: blank (a pause)
        }
        return .empty
    }

    /// Off time of event `i`, given the next one.
    func offTime(_ i: Int) -> Double {
        let e = events[i]
        let reading = max(rules.minDuration, Double(e.text.count) / rules.cps)
        var off = min(max(e.end + rules.tail, e.start + reading), e.start + rules.maxDuration)
        if i + 1 < events.count {
            let next = events[i + 1].start
            if next - off < rules.chainGap { off = next - rules.minGap }  // chain (or don't overlap)
        }
        return off
    }

    public mutating func prune(now: Double) {
        // Keep the last few; drop subtitles that ended more than 10 s ago.
        while events.count > 2, offTime(0) < now - 10 { events.removeFirst() }
    }

    /// Removes subtitles that start inside `window` (their sound was cut).
    public mutating func drop(heardIn window: ClosedRange<Double>) {
        events.removeAll { window.contains($0.start) }
    }

    public mutating func reset() {
        waiting = [:]
        nextIndex = 0
        events = []
    }

    /// Splits a long text into subtitles of ≤ maxLines × maxChars, balanced, preferring cuts after
    /// punctuation; times are shared out by character count.
    public func split(_ p: Piece) -> [Piece] {
        let limit = rules.maxChars * rules.maxLines
        guard p.text.count > limit else { return [p] }
        let words = p.text.split(separator: " ").map(String.init)
        let n = words.count
        // Fewest chunks first, then balance: dp over word prefixes.
        let minChunks = Int((Double(p.text.count) / Double(limit)).rounded(.up))
        var best: [Int]?
        for chunks in minChunks...max(minChunks, n) {
            if let cuts = Self.cuts(words, chunks: chunks, limit: limit) {
                best = cuts
                break
            }
        }
        guard let cuts = best else { return [p] }
        var out: [Piece] = []
        let total = Double(p.text.count)
        var from = 0
        var t = p.start
        for to in cuts + [n] {
            let text = words[from..<to].joined(separator: " ")
            let dur = (p.end - p.start) * Double(text.count + 1) / (total + 1)
            out.append(Piece(text: text, start: t, end: t + dur))
            t += dur
            from = to
        }
        return out
    }

    /// Cut positions splitting `words` into `chunks` pieces of ≤ limit characters, minimizing
    /// imbalance and rewarding cuts after punctuation. Nil if impossible.
    static func cuts(_ words: [String], chunks: Int, limit: Int) -> [Int]? {
        let n = words.count
        guard chunks >= 1, chunks <= n else { return nil }
        var prefix = [0]
        for w in words { prefix.append(prefix.last! + w.count + 1) }
        func len(_ a: Int, _ b: Int) -> Int { prefix[b] - prefix[a] - 1 }
        let target = Double(len(0, n)) / Double(chunks)
        let inf = Double.infinity
        // dp[k][j]: best cost of words[0..<j] in k chunks; back[k][j]: start of the last chunk.
        var dp = Array(repeating: Array(repeating: inf, count: n + 1), count: chunks + 1)
        var back = Array(repeating: Array(repeating: 0, count: n + 1), count: chunks + 1)
        dp[0][0] = 0
        for k in 1...chunks {
            for j in k...n {
                for i in (k - 1)..<j where dp[k - 1][i] < inf {
                    let l = len(i, j)
                    guard l <= limit else { continue }
                    var c = dp[k - 1][i] + pow(Double(l) - target, 2)
                    if j < n, let last = words[j - 1].last, ",.;:?!".contains(last) { c -= 200 }
                    if c < dp[k][j] {
                        dp[k][j] = c
                        back[k][j] = i
                    }
                }
            }
        }
        guard dp[chunks][n] < inf else { return nil }
        var cuts: [Int] = []
        var j = n
        for k in stride(from: chunks, to: 1, by: -1) {
            j = back[k][j]
            cuts.insert(j, at: 0)
        }
        return cuts
    }
}
