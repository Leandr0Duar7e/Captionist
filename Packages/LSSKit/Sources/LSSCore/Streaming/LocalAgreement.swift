import Foundation

/// Commit policy for a sliding-window Whisper decoder (port of `bench/scripts/whisper_stream.py`,
/// final config: 4 s window, 0.2 s hop, prompt on).
///
/// Every hop the engine decodes audio `[bufferStart, now]` and passes the words here with absolute
/// times. Words two consecutive hypotheses agree on are committed (LocalAgreement-2).
public struct LocalAgreement: Sendable {
    public var maxWindow: Double
    public private(set) var committed: [TimedWord] = []
    public private(set) var pending: [TimedWord] = []
    public private(set) var bufferStart: Double = 0

    public init(maxWindow: Double = 4.0) {
        self.maxWindow = maxWindow
    }

    /// Last 200 characters of committed text, used as the decoder prompt.
    public var prompt: String {
        String(committed.map(\.text).joined(separator: " ").suffix(200))
    }

    /// Feeds one hypothesis; returns the newly committed words.
    public mutating func process(hypothesis: [TimedWord], audioNow: Double, isLast: Bool = false) -> [TimedWord] {
        var hyp = hypothesis
        // Positional skip: drop the part that re-transcribes words committed inside this window.
        let cw = committed.filter { $0.end > bufferStart }.map { Self.norm($0.text) }
        let hn = hyp.map { Self.norm($0.text) }
        if !cw.isEmpty && !hn.isEmpty {
            var cut = 0
            for block in Self.matchingBlocks(cw, hn) where block.size > 0 && block.a + block.size >= cw.count - 2 {
                cut = max(cut, block.b + block.size + (cw.count - block.a - block.size))
            }
            hyp = Array(hyp.dropFirst(min(cut, hyp.count)))
        }
        // Overlap strip against the committed suffix (up to 5 words).
        for k in stride(from: min(5, committed.count, hyp.count), to: 0, by: -1) {
            if committed.suffix(k).map({ Self.norm($0.text) }) == hyp.prefix(k).map({ Self.norm($0.text) }) {
                hyp.removeFirst(k)
                break
            }
        }
        // LocalAgreement-2 with the previous hypothesis.
        var agreed = 0
        while agreed < min(pending.count, hyp.count), Self.norm(pending[agreed].text) == Self.norm(hyp[agreed].text) {
            agreed += 1
        }
        if isLast { agreed = hyp.count }
        var newly = Array(hyp.prefix(agreed))
        committed += newly
        pending = Array(hyp.dropFirst(agreed))

        // Trim the window at a committed word boundary, preferring a sentence end.
        if let lastWord = committed.last, audioNow - bufferStart > maxWindow {
            let cut = committed.last { $0.text.last.map { ".!?".contains($0) } ?? false } ?? lastWord
            if cut.end > bufferStart {
                bufferStart = cut.end
                pending = pending.filter { $0.start >= bufferStart }
            }
        }
        // Hard cap: force-commit pending words that would fall out of the window.
        if !isLast && audioNow - bufferStart > maxWindow * 1.5 {
            let newStart = audioNow - maxWindow
            let forced = pending.filter { $0.end <= newStart }
            committed += forced
            newly += forced
            pending = pending.filter { $0.end > newStart }
            bufferStart = newStart
        }
        if committed.count > 400 { committed.removeFirst(committed.count - 200) }
        return newly
    }

    /// Commits the pending words as they are (the speaker paused, D-32). Later hypotheses that
    /// re-transcribe them are stripped by the overlap checks above.
    public mutating func commitPending() -> [TimedWord] {
        let words = pending
        committed += words
        pending = []
        return words
    }

    /// Restarts the window at `time` (VAD-04: context reset, or after a long silence).
    public mutating func reset(at time: Double) {
        committed = []
        pending = []
        bufferStart = time
    }

    /// Moves the window start forward without decoding (silence skipped by the VAD gate).
    public mutating func advanceStart(to time: Double) {
        guard time > bufferStart else { return }
        bufferStart = time
        pending = []
    }

    static func norm(_ w: String) -> String {
        String(
            w.lowercased().unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) || $0 == "_" }.map(
                Character.init))
    }

    struct Block: Equatable {
        var a: Int
        var b: Int
        var size: Int
    }

    /// `difflib.SequenceMatcher(autojunk=False).get_matching_blocks()` without the sentinel.
    static func matchingBlocks(_ a: [String], _ b: [String]) -> [Block] {
        var blocks: [Block] = []
        var queue = [(0, a.count, 0, b.count)]
        while let (alo, ahi, blo, bhi) = queue.popLast() {
            let m = longestMatch(a, b, alo, ahi, blo, bhi)
            guard m.size > 0 else { continue }
            blocks.append(m)
            if alo < m.a && blo < m.b { queue.append((alo, m.a, blo, m.b)) }
            if m.a + m.size < ahi && m.b + m.size < bhi { queue.append((m.a + m.size, ahi, m.b + m.size, bhi)) }
        }
        return blocks.sorted { ($0.a, $0.b) < ($1.a, $1.b) }
    }

    static func longestMatch(_ a: [String], _ b: [String], _ alo: Int, _ ahi: Int, _ blo: Int, _ bhi: Int) -> Block {
        var best = Block(a: alo, b: blo, size: 0)
        var prev = [Int: Int]()
        for i in alo..<ahi {
            var cur = [Int: Int]()
            for j in blo..<bhi where a[i] == b[j] {
                let k = (prev[j - 1] ?? 0) + 1
                cur[j] = k
                if k > best.size { best = Block(a: i - k + 1, b: j - k + 1, size: k) }
            }
            prev = cur
        }
        return best
    }
}
