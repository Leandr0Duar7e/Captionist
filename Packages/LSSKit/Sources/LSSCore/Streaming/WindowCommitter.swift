import Foundation

/// Commits words from overlapping offline windows (v0.5 quality mode, research/19 E1, research/20 WP3).
///
/// Each window covers [start, end] of the stream and is decoded with full context. A word is committed
/// from the first window in which its midpoint lies in [commitFrom, end - rightContext): it then has at
/// least `rightContext` seconds of audio after it, so the model has heard how it ends. The next window
/// continues from there. A seam guard drops a word that an overlapping window emits again with
/// slightly shifted times. Port of `bench/docker/nemo/scripts/windowed.py` (7.39 % WER on Europarl-ST pt
/// at hop 1 s, right 1 s).
public struct WindowCommitter: Sendable {
    public let rightContext: Double
    /// A word left tentative by one window can come back from the next one up to a frame or two
    /// earlier, i.e. just before `commitFrom`; within this margin it is still taken (the seam guard
    /// drops it if it was in fact already committed).
    public let seamTolerance: Double
    /// Committed up to here (stream seconds): words with a midpoint before it are already out.
    public private(set) var commitFrom: Double = 0
    private var recent: [TimedWord] = []

    public init(rightContext: Double = 1.0, seamTolerance: Double = 0) {
        self.rightContext = rightContext
        self.seamTolerance = seamTolerance
    }

    /// `words` carry absolute stream times. `isLast` (end of stream) commits everything after `commitFrom`.
    /// Returns (committed, tentative): tentative words are in the right-context zone of this window.
    public mutating func process(_ words: [TimedWord], windowEnd: Double, isLast: Bool = false)
        -> (committed: [TimedWord], tentative: [TimedWord])
    {
        let until = isLast ? Double.infinity : windowEnd - rightContext
        var out: [TimedWord] = []
        var pending: [TimedWord] = []
        for w in words {
            let mid = (w.start + w.end) / 2
            if mid < commitFrom - seamTolerance { continue }
            if mid >= until {
                pending.append(w)
                continue
            }
            out.append(w)
        }
        out.removeFirst(seamRepeat(out))
        if until.isFinite { commitFrom = max(commitFrom, until) }
        recent = Array((recent + out).suffix(3))
        return (out, pending)
    }

    public mutating func reset() {
        commitFrom = 0
        recent = []
    }

    /// How many words at the start of a new batch repeat the end of what was already committed, in
    /// order (the seam: an overlapping window re-emits the tail it already gave). Only the batch start
    /// is checked, so a real repeat inside speech ("de ajudas de Estado") is never dropped.
    func seamRepeat(_ batch: [TimedWord]) -> Int {
        for k in stride(from: min(3, batch.count, recent.count), through: 1, by: -1) {
            let tail = Array(recent.suffix(k))
            if (0..<k).allSatisfy({ isRepeat(batch[$0], of: tail[$0]) }) { return k }
        }
        return 0
    }

    /// The same word coming back from an overlapping window: close in time (within 0.25 s plus the
    /// engine's timing jitter, `seamTolerance`) and the same word, or a variant of it ("krympning" /
    /// "krympningar", "sju" / "7", "I" / "Idag"). User test 11-22: Swedish showed such doubles.
    func isRepeat(_ w: TimedWord, of p: TimedWord) -> Bool {
        guard w.start < p.end + 0.25 + seamTolerance else { return false }
        let a = Self.key(w.text)
        let b = Self.key(p.text)
        if a == b { return true }
        if a.allSatisfy(\.isNumber) != b.allSatisfy(\.isNumber), min(a.count, b.count) <= 4 {
            return w.start < p.end + 0.1  // "sju" / "7": same slot only
        }
        let short = min(a.count, b.count)
        return short >= 1 && (a.hasPrefix(b) || b.hasPrefix(a)) && (short >= 4 || w.start < p.end)
    }

    static func key(_ s: String) -> String {
        s.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: ".,?!"))
    }
}
