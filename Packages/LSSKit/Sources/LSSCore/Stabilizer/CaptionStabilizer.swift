import Foundation

/// One overlay line: frozen text first, then the dimmed provisional part.
public struct CaptionLine: Equatable, Sendable {
    public var committed: String
    public var provisional: String

    public init(committed: String = "", provisional: String = "") {
        self.committed = committed
        self.provisional = provisional
    }

    public var text: String {
        [committed, provisional].filter { !$0.isEmpty }.joined(separator: " ")
    }
}

/// What the overlay draws. Plain text only (D-23: no links or markup).
public struct CaptionState: Equatable, Sendable {
    public var lines: [CaptionLine]

    public init(lines: [CaptionLine] = []) { self.lines = lines }
    public static let empty = CaptionState()
    public var isEmpty: Bool { lines.allSatisfy { $0.text.isEmpty } }
}

/// Decides what the viewer sees (DISP-01..04): committed text is frozen, the provisional tail is
/// dimmed and trimmed, at most `maxLines` × `maxChars`, cleared after `fadeAfter` of no change.
public struct CaptionStabilizer: Sendable {
    public var maxLines = 2
    public var maxChars = 42
    public var fadeAfter: Double = 4.0
    /// Hide the last word of a provisional translation while it has at least this many words.
    public var maskLastWordFrom = 4

    private var committedWords: [String] = []
    private var provisionalWords: [String] = []
    // Translate mode: clause index -> committed translation; contiguous prefix is shown.
    private var clauseTexts: [Int: String] = [:]
    private var nextClauseToShow = 0
    private var draft: (fromClause: Int, text: String)?
    private var lastChange: Double = 0

    public init() {}

    // MARK: Transcribe-only

    /// Stable words are frozen; tentative words replace the previous tentative words.
    public mutating func applyTranscript(_ update: TranscriptUpdate, now: Double) {
        guard !update.isEmpty else { return }
        revive(now: now)
        for w in update.newStable {
            if w.allSatisfy(\.isPunctuation), let last = committedWords.popLast() {
                committedWords.append(last + w)
            } else {
                committedWords.append(w)
            }
        }
        provisionalWords = update.tentative
        lastChange = now
        trimHistory()
    }

    // MARK: Translate

    public mutating func applyTranslation(_ output: SchedulerOutput, now: Double) {
        revive(now: now)
        switch output {
        case .committed(let clause, let text):
            clauseTexts[clause] = text
            while let t = clauseTexts.removeValue(forKey: nextClauseToShow) {
                committedWords += t.split(separator: " ").map(String.init)
                nextClauseToShow += 1
            }
            if let d = draft, d.fromClause < nextClauseToShow { draft = nil }
        case .draft(let fromClause, let text):
            guard fromClause >= nextClauseToShow else { return }  // stale: overlaps committed text
            draft = (fromClause, text)
        }
        provisionalWords = draft.map { Self.provisional($0.text, maskLastWordFrom: maskLastWordFrom) } ?? []
        lastChange = now
        trimHistory()
    }

    // MARK: Output

    public func state(now: Double) -> CaptionState {
        if now - lastChange >= fadeAfter { return .empty }
        return Self.layout(
            committed: committedWords, provisional: provisionalWords,
            maxChars: maxChars, maxLines: maxLines)
    }

    /// After the fade, the next words start on a clean screen.
    private mutating func revive(now: Double) {
        if now - lastChange >= fadeAfter, !(committedWords.isEmpty && provisionalWords.isEmpty) {
            committedWords = []
            provisionalWords = []
        }
    }

    public mutating func reset() {
        self = CaptionStabilizer(copyingSettingsFrom: self)
    }

    private init(copyingSettingsFrom other: CaptionStabilizer) {
        maxLines = other.maxLines
        maxChars = other.maxChars
        fadeAfter = other.fadeAfter
        maskLastWordFrom = other.maskLastWordFrom
    }

    /// Drops words of lines that scrolled away, so the wrap of visible lines never shifts.
    private mutating func trimHistory() {
        let lines = Self.wrap(committedWords, maxChars: maxChars)
        let keepLines = maxLines + 1
        guard lines.count > keepLines else { return }
        let drop = lines.prefix(lines.count - keepLines).reduce(0) { $0 + $1.count }
        committedWords.removeFirst(drop)
    }

    /// DISP-02: no sentence-ending punctuation while the source is unfinished; last word masked.
    static func provisional(_ text: String, maskLastWordFrom: Int) -> [String] {
        var words = text.split(separator: " ").map(String.init)
        if words.count >= maskLastWordFrom { words.removeLast() }
        if var last = words.popLast() {
            while let c = last.last, ".!?…".contains(c) { last.removeLast() }
            if !last.isEmpty { words.append(last) }
        }
        return words
    }

    static func wrap(_ words: [String], maxChars: Int) -> [[String]] {
        var lines: [[String]] = []
        var current: [String] = []
        var length = 0
        for w in words {
            let add = current.isEmpty ? w.count : w.count + 1
            if !current.isEmpty && length + add > maxChars {
                lines.append(current)
                current = [w]
                length = w.count
            } else {
                current.append(w)
                length += add
            }
        }
        if !current.isEmpty { lines.append(current) }
        return lines
    }

    /// Wraps committed + provisional words together and keeps the last `maxLines` lines.
    static func layout(committed: [String], provisional: [String], maxChars: Int, maxLines: Int) -> CaptionState {
        let all = committed.map { ($0, true) } + provisional.map { ($0, false) }
        guard !all.isEmpty else { return .empty }
        let wrapped = wrap(all.map(\.0), maxChars: maxChars)
        var lines: [CaptionLine] = []
        var i = 0
        for line in wrapped {
            var c: [String] = []
            var p: [String] = []
            for w in line {
                if all[i].1 { c.append(w) } else { p.append(w) }
                i += 1
            }
            lines.append(CaptionLine(committed: c.joined(separator: " "), provisional: p.joined(separator: " ")))
        }
        return CaptionState(lines: Array(lines.suffix(maxLines)))
    }
}
