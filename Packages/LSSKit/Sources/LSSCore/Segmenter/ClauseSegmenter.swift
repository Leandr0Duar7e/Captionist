import Foundation

/// A closed clause: translated once, then frozen on screen (D-16).
public struct Clause: Equatable, Sendable {
    public var index: Int
    public var text: String
    /// Range of the clause in the stable word list.
    public var words: Range<Int>
}

/// Splits the stable word stream into clauses (port of `bench/scripts/e2e_sim.py`, policy `clause`).
///
/// A clause closes at a word ending in `. ? ! , ; :`, after `maxWords` words, or at the end of an
/// utterance. Words after the last closed clause form the open tail.
public struct ClauseSegmenter: Sendable {
    public var maxWords: Int
    public private(set) var words: [String] = []
    public private(set) var clauses: [Clause] = []
    /// Index of the first word not yet in a closed clause.
    public private(set) var unitStart = 0

    public init(maxWords: Int = 8) {
        self.maxWords = maxWords
    }

    /// Appends stable words and returns the clauses this closed.
    public mutating func append(_ newWords: [String], endOfUtterance: Bool = false) -> [Clause] {
        words.append(contentsOf: newWords)
        var closed: [Clause] = []
        var i = unitStart
        while i < words.count {
            let isEnd = Self.endsClause(words[i])
            let isLast = i == words.count - 1
            if isEnd || i - unitStart + 1 >= maxWords || (endOfUtterance && isLast) {
                closed.append(close(through: i))
            }
            i += 1
        }
        if endOfUtterance && unitStart < words.count {
            closed.append(close(through: words.count - 1))
        }
        return closed
    }

    /// Words not in a closed clause yet.
    public var openTail: [String] { Array(words[unitStart...]) }

    /// First word to send to the draft engine: all uncommitted text, from the first clause
    /// still waiting for its committed translation, capped to the last `cap` words (LAT-05).
    public func draftStart(firstPendingClause: Int?, cap: Int) -> Int {
        guard let k = firstPendingClause, k < clauses.count else { return unitStart }
        return max(clauses[k].words.lowerBound, words.count - cap)
    }

    /// Clause index that the word at `wordIndex` belongs to (closed clauses, else the next index).
    public func clauseIndex(ofWord wordIndex: Int) -> Int {
        clauses.firstIndex { $0.words.contains(wordIndex) } ?? clauses.count
    }

    private mutating func close(through i: Int) -> Clause {
        let clause = Clause(index: clauses.count, text: words[unitStart...i].joined(separator: " "),
                            words: unitStart..<(i + 1))
        clauses.append(clause)
        unitStart = i + 1
        return clause
    }

    static func endsClause(_ word: String) -> Bool {
        guard let last = word.last else { return false }
        return ".?!,;:".contains(last)
    }

    /// Frees memory on long sessions; indices keep counting.
    public mutating func reset() {
        words = []
        clauses = []
        unitStart = 0
    }
}
