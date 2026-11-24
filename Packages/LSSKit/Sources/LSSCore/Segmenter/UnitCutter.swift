import Foundation

/// Cuts timed words into translation units for the quality mode (v0.5, research/20 WP5).
/// Port of `bench/scripts/qsim.py`.
///
/// Strict sync rule: a unit must be translated before its first word is heard, i.e.
/// `unit_end + asrLag + mtBudget <= unit_start + delay`. A whole sentence is taken when it fits;
/// otherwise the longest prefix that fits, preferring a clause boundary, then a word that can end a
/// phrase (not an article or preposition).
///
/// Online: words arrive as the engine commits them (times in stream seconds). A unit is cut as soon as
/// its outcome is known: its sentence end arrived, a word past the budget arrived, or the clock passed
/// the point by which every word inside the budget must have been committed (`tick`).
public struct UnitCutter: Sendable {
    public struct Unit: Equatable, Sendable {
        public var words: [TimedWord]
        /// The unit is a whole sentence (it ends with . ? ! …).
        public var whole: Bool
        public var text: String { words.map(\.text).joined(separator: " ") }
        public var start: Double { words.first?.start ?? 0 }
        public var end: Double { words.last?.end ?? 0 }
    }

    public struct Config: Sendable {
        /// The playback delay D (s).
        public var delay: Double
        /// Worst-case time from a word's end to its commit by the speech engine (s).
        public var asrLag: Double
        /// Time reserved for translation (s).
        public var mtBudget: Double

        /// No defaults: the delay comes from the driver, the lag from `EngineMatrix`.
        public init(delay: Double, asrLag: Double, mtBudget: Double) {
            self.delay = delay
            self.asrLag = asrLag
            self.mtBudget = mtBudget
        }
    }

    public let config: Config
    /// Prefer a prefix ending on a word that can end a phrase (not "the", "de"...) over any fitting word.
    /// False reproduces qsim.py exactly.
    public var preferPhraseEnd = true
    private let boundary: BoundaryWords
    public private(set) var open: [TimedWord] = []

    public init(language: Language, config: Config) {
        self.config = config
        boundary = BoundaryWords(language: language)
    }

    /// Adds committed words; returns the units whose cut is now decided.
    public mutating func add(_ words: [TimedWord]) -> [Unit] {
        open += words
        return cut(now: nil)
    }

    /// The audio clock (stream seconds of the newest audio fed to the engine) moved on.
    public mutating func tick(now: Double) -> [Unit] { cut(now: now) }

    /// End of stream or a context reset: everything open becomes units.
    public mutating func flush() -> [Unit] {
        var out = cut(now: .infinity)
        if !open.isEmpty {
            out.append(Unit(words: open, whole: BoundaryWords.endsSentence(open.last!.text)))
            open = []
        }
        return out
    }

    public mutating func reset() { open = [] }

    private func budget(_ start: Double) -> Double { start + config.delay - config.asrLag - config.mtBudget }

    private mutating func cut(now: Double?) -> [Unit] {
        var out: [Unit] = []
        while let first = open.first {
            let budget = budget(first.start)
            let sentenceEnd = open.firstIndex { BoundaryWords.endsSentence($0.text) }
            let end: Int
            if let j = sentenceEnd, open[j].end <= budget {
                out.append(Unit(words: Array(open[...j]), whole: true))
                open.removeFirst(j + 1)
                continue
            } else if let j = sentenceEnd {
                end = bestPrefix(upTo: j, budget: budget)  // the sentence is known, but too long
            } else if open.contains(where: { $0.end > budget }) {
                end = bestPrefix(upTo: open.count - 1, budget: budget)  // a word past the budget arrived
            } else if let now, now >= budget + config.asrLag {
                // Every word inside the budget has been committed by now.
                end = bestPrefix(upTo: open.count, budget: budget)
            } else {
                break
            }
            out.append(Unit(words: Array(open[...end]), whole: false))
            open.removeFirst(end + 1)
        }
        return out
    }

    /// Index of the last word of the best prefix among `open[0..<limit]` that ends within the budget.
    private func bestPrefix(upTo limit: Int, budget: Double) -> Int {
        let feasible = (0..<min(limit, open.count)).filter { open[$0].end <= budget }
        let clause = feasible.filter { x in
            BoundaryWords.endsSoft(open[x].text) || (x + 1 < open.count && boundary.opensClause(open[x + 1].text))
        }
        if let c = clause.last { return c }
        if preferPhraseEnd, let e = feasible.last(where: { boundary.canEnd(open[$0].text) }) { return e }
        return feasible.last ?? 0
    }
}
