import Foundation

/// What the overlay draws: one finished block, at most two lines. Plain text only (D-23).
public struct CaptionState: Equatable, Sendable {
    public var lines: [String]

    public init(lines: [String] = []) { self.lines = lines }
    public static let empty = CaptionState()
    public var isEmpty: Bool { lines.allSatisfy(\.isEmpty) }
}

/// Shows finished blocks one at a time (D-31): a new block replaces the previous one, in block
/// order, never before the previous one was up for `minShow` s. Nothing provisional is ever shown.
public struct BlockPresenter: Sendable {
    public var maxChars = 42
    public var minShow: Double = 1.0
    /// With more blocks than this waiting, skip to the newest (DISP-05).
    public var maxBacklog = 2

    private var ready: [Int: (text: String, notBefore: Double)] = [:]
    private var nextIndex = 0
    private var queue: [(text: String, notBefore: Double)] = []
    private var current: (text: String, shownAt: Double)?

    public init() {}

    /// A finished block (source text or its translation). Empty text is skipped.
    /// `notBefore`: head-start mode (D-34) holds a block until its first word is heard.
    public mutating func add(index: Int, text: String, now: Double, notBefore: Double = 0) {
        ready[index] = (text, notBefore)
        while let t = ready.removeValue(forKey: nextIndex) {
            nextIndex += 1
            if !t.text.isEmpty { queue.append(t) }
        }
        advance(now: now)
    }

    /// Moves the next waiting block on screen when the current one has been up long enough.
    public mutating func advance(now: Double) {
        guard !queue.isEmpty else { return }
        if let c = current, now - c.shownAt < minShow, !isFaded(now: now) { return }
        if queue.count > maxBacklog { queue.removeFirst(queue.count - 1) }
        guard now >= queue[0].notBefore else { return }
        current = (queue.removeFirst().text, now)
    }

    public func state(now: Double) -> CaptionState {
        guard let c = current, !isFaded(now: now) else { return .empty }
        return CaptionState(lines: Self.lines(c.text, maxChars: maxChars))
    }

    private func isFaded(now: Double) -> Bool {
        guard let c = current else { return true }
        return now - c.shownAt >= Self.fadeAfter(c.text)
    }

    /// How long a block stays without a newer one: reading time + 1.5 s, 2…6 s.
    public static func fadeAfter(_ text: String) -> Double {
        min(6, max(2, Double(text.count) / 15 + 1.5))
    }

    /// One line, or two balanced lines split at a word (preferably after punctuation). Longer text
    /// still uses two lines; the view scales it down.
    static func lines(_ text: String, maxChars: Int) -> [String] {
        guard text.count > maxChars else { return [text] }
        let words = text.split(separator: " ").map(String.init)
        guard words.count > 1 else { return [text] }
        var best = 1
        var bestCost = Int.max
        for k in 1..<words.count {
            let a = words[..<k].joined(separator: " ").count
            let b = words[k...].joined(separator: " ").count
            var cost = max(a, b) * 10 + abs(a - b)
            if let c = words[k - 1].last, ",.;:?!".contains(c) { cost -= 60 }
            if cost < bestCost {
                bestCost = cost
                best = k
            }
        }
        return [words[..<best].joined(separator: " "), words[best...].joined(separator: " ")]
    }
}
