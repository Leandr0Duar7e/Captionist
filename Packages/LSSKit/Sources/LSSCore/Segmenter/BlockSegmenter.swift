import Foundation

/// A closed caption block: translated once (or shown as is in transcribe mode), never changed (D-31).
public struct Clause: Equatable, Sendable {
    public var index: Int
    public var text: String
    /// Range of the block in the stable word stream.
    public var words: Range<Int>
    /// When the block's first word arrived from the recognizer (pipeline clock, s); head-start
    /// mode uses it to show the block when that word is heard (D-34).
    public var firstWordAt: Double

    public init(index: Int, text: String, words: Range<Int>, firstWordAt: Double = 0) {
        self.index = index
        self.text = text
        self.words = words
        self.firstWordAt = firstWordAt
    }
}

/// When a block closes (D-32, research/17). The first rule that fires wins:
/// 1. a sentence end (`. ? !`) from `sentenceMinWords` words;
/// 2. a pause of `pause` s from `minWords` words, unless the last word needs what follows;
///    any pause of `longPause` s closes whatever is open;
/// 3. from `softFrom` words, a comma or a word that opens a clause ("and", "que", "som"…);
/// 4. `maxWords` words or `maxSeconds` since the block's first word arrived: cut at the best point
///    among the last four words.
public struct BlockPolicy: Sendable, Equatable {
    // research/17: rule s4-m12-t3.5-n4 (latency pass, user 11-01). maxSeconds counts from the first
    // word's arrival, ~0.6 s after it was spoken (the simulator's 3.5 s counts from speech).
    public var pause: Double = 0.3
    public var minWords = 4
    public var longPause: Double = 2.0
    public var sentenceMinWords = 2
    public var softFrom = 4
    public var maxWords = 12
    public var maxSeconds: Double = 2.9

    public init() {}
}

/// Splits the stable word stream into caption blocks. The clock and the pause length are passed
/// in, so it is a pure state machine.
public struct BlockSegmenter: Sendable {
    public let policy: BlockPolicy
    private let words: BoundaryWords
    /// Words of the open block.
    public private(set) var open: [String] = []
    private var openedAt: Double?
    private var nextIndex = 0
    private var consumed = 0

    public init(policy: BlockPolicy = BlockPolicy(), language: Language) {
        self.policy = policy
        words = BoundaryWords(language: language)
    }

    /// Appends stable words that arrived at `now`; returns the blocks this closed.
    public mutating func append(_ newWords: [String], now: Double) -> [Clause] {
        var closed: [Clause] = []
        for w in newWords where !w.isEmpty {
            if w.allSatisfy(\.isPunctuation) {
                // "▁." after a pause cut: attach to the open word, or drop it if its block is gone.
                guard let last = open.popLast() else { continue }
                open.append(last + w)
            } else {
                if open.count >= policy.softFrom, words.opensClause(w), let last = open.last, words.canEnd(last) {
                    closed.append(close(count: open.count))
                }
                open.append(w)
                if openedAt == nil { openedAt = now }
            }
            if let c = closeAfterWord(now: now) { closed.append(c) }
        }
        return closed
    }

    /// Called with the current silence length; a pause closes the open block.
    public mutating func pause(silence: Double) -> [Clause] {
        guard let last = open.last else { return [] }
        if silence >= policy.longPause
            || (silence >= policy.pause && open.count >= policy.minWords && words.canEnd(last))
        {
            return [close(count: open.count)]
        }
        return []
    }

    /// The recognizer is still building `growing` (not final yet). If it opens a clause, the open
    /// block closes now instead of when that word becomes final (~0.4 s later). A wrong guess only
    /// moves the cut point; the block text is always final words.
    public mutating func peek(growing: String?) -> [Clause] {
        guard let g = growing, open.count >= policy.softFrom, words.opensClause(g), let last = open.last,
            words.canEnd(last)
        else { return [] }
        return [close(count: open.count)]
    }

    /// The text a pause would close if `pending` words were finalized first, or nil if a pause
    /// would not close the block (used to translate it in the background, D-33).
    public func textIfPauseCloses(adding pending: [String]) -> String? {
        var copy = self
        _ = copy.append(pending, now: openedAt ?? 0)
        guard copy.open.count == open.count + pending.filter({ !$0.allSatisfy(\.isPunctuation) }).count,
            let last = copy.open.last, copy.open.count >= policy.minWords, words.canEnd(last)
        else { return nil }
        return copy.open.joined(separator: " ")
    }

    /// Time cap: a block that has been open `maxSeconds` closes at its best cut point.
    public mutating func tick(now: Double) -> [Clause] {
        guard let t = openedAt, now - t >= policy.maxSeconds, open.count >= policy.minWords else { return [] }
        let c = close(count: bestCut())
        if !open.isEmpty { openedAt = now }
        return [c]
    }

    /// Closes whatever is open (end of stream, context reset).
    public mutating func closeAll() -> [Clause] {
        open.isEmpty ? [] : [close(count: open.count)]
    }

    private mutating func closeAfterWord(now: Double) -> Clause? {
        guard let last = open.last else { return nil }
        if BoundaryWords.endsSentence(last), open.count >= min(policy.sentenceMinWords, policy.minWords) {
            return close(count: open.count)
        }
        if BoundaryWords.endsSoft(last), open.count >= policy.softFrom {
            return close(count: open.count)
        }
        if open.count >= policy.maxWords {
            let c = close(count: bestCut())
            if !open.isEmpty { openedAt = now }
            return c
        }
        return nil
    }

    /// Words to close: the latest good cut among the last four words. After punctuation beats
    /// before a clause word, which beats any word that may end a block.
    func bestCut() -> Int {
        var best = open.count
        var score = -1
        for j in stride(from: open.count - 1, through: max(0, open.count - 4), by: -1) {
            let w = open[j]
            let s: Int
            if BoundaryWords.endsSentence(w) || BoundaryWords.endsSoft(w) {
                s = 3
            } else if j + 1 < open.count, words.opensClause(open[j + 1]), words.canEnd(w) {
                s = 2
            } else if words.canEnd(w) {
                s = 1
            } else {
                s = 0
            }
            if s > score {
                score = s
                best = j + 1
            }
        }
        return best
    }

    private mutating func close(count: Int) -> Clause {
        let n = min(max(count, 1), open.count)
        let clause = Clause(
            index: nextIndex, text: open.prefix(n).joined(separator: " "), words: consumed..<(consumed + n),
            firstWordAt: openedAt ?? 0)
        nextIndex += 1
        consumed += n
        open.removeFirst(n)
        if open.isEmpty { openedAt = nil }
        return clause
    }
}

/// Per-language cut points (research/17 §5).
struct BoundaryWords: Sendable {
    let opening: Set<String>
    let noEnd: Set<String>

    init(language: Language) {
        switch language.baseCode {
        case "pt":
            opening = [
                "e", "mas", "porque", "que", "quando", "onde", "enquanto", "se", "embora", "então", "pois", "ou",
            ]
            noEnd = [
                "o", "a", "os", "as", "um", "uma", "uns", "umas", "de", "do", "da", "dos", "das", "em", "no", "na",
                "nos", "nas", "por", "pelo", "pela", "para", "com", "sem", "sobre", "entre", "ao", "à", "aos", "às",
                "é", "são", "era", "foi", "ser", "estar", "está", "estão", "vai", "vão", "pode", "podem", "tem",
                "têm", "há", "não", "muito", "mais", "e", "mas", "ou", "que", "se", "quando", "como", "porque",
                "meu", "minha", "seu", "sua", "este", "esta", "esse", "essa",
            ]
        case "sv":
            opening = [
                "och", "men", "så", "att", "som", "eftersom", "när", "där", "medan", "om", "eller", "utan", "vilket",
            ]
            noEnd = [
                "en", "ett", "den", "det", "de", "denna", "detta", "dessa", "min", "din", "sin", "vår", "er", "i",
                "på", "av", "till", "för", "med", "från", "om", "under", "över", "vid", "hos", "är", "var", "vara",
                "blir", "blev", "har", "hade", "ska", "skulle", "kan", "kunde", "vill", "måste", "kommer", "att",
                "inte", "och", "men", "eller", "som", "så", "när", "eftersom",
            ]
        default:
            opening = [
                "and", "but", "so", "because", "which", "who", "whom", "whose", "that", "when", "where", "while",
                "if", "although", "though", "since", "unless", "or",
            ]
            noEnd = [
                "a", "an", "the", "this", "that", "these", "those", "my", "your", "his", "her", "its", "our",
                "their", "to", "of", "in", "on", "at", "for", "with", "from", "by", "about", "into", "over",
                "under", "as", "than", "is", "are", "was", "were", "be", "been", "am", "will", "would", "can",
                "could", "should", "must", "may", "might", "do", "does", "did", "have", "has", "had", "not", "no",
                "very", "and", "but", "or", "so", "because", "which", "who", "if", "when",
            ]
        }
    }

    static func bare(_ w: String) -> String {
        String(w.lowercased().unicodeScalars.filter { CharacterSet.letters.contains($0) || $0 == "'" || $0 == "’" })
    }

    func opensClause(_ w: String) -> Bool { opening.contains(Self.bare(w)) }

    /// False for words that need what follows (articles, prepositions, auxiliaries, "not"...).
    func canEnd(_ w: String) -> Bool {
        Self.endsSentence(w) || Self.endsSoft(w) || !noEnd.contains(Self.bare(w))
    }

    static func endsSentence(_ w: String) -> Bool { w.last.map { ".?!…".contains($0) } ?? false }
    static func endsSoft(_ w: String) -> Bool { w.last.map { ",;:".contains($0) } ?? false }
}
