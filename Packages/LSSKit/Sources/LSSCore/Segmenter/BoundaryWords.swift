import Foundation

/// A translation unit handed to the scheduler: its index (display order) and source text.
public struct Clause: Equatable, Sendable {
    public var index: Int
    public var text: String

    public init(index: Int, text: String) {
        self.index = index
        self.text = text
    }
}

/// Per-language cut points (research/17 §5).
struct BoundaryWords: Sendable {
    let opening: Set<String>
    let noEnd: Set<String>

    init(language: Language) {
        switch language {
        case .portugueseBR, .portuguesePT:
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
        case .swedish:
            opening = [
                "och", "men", "så", "att", "som", "eftersom", "när", "där", "medan", "om", "eller", "utan", "vilket",
            ]
            noEnd = [
                "en", "ett", "den", "det", "de", "denna", "detta", "dessa", "min", "din", "sin", "vår", "er", "i",
                "på", "av", "till", "för", "med", "från", "om", "under", "över", "vid", "hos", "är", "var", "vara",
                "blir", "blev", "har", "hade", "ska", "skulle", "kan", "kunde", "vill", "måste", "kommer", "att",
                "inte", "och", "men", "eller", "som", "så", "när", "eftersom",
            ]
        case .english:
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
