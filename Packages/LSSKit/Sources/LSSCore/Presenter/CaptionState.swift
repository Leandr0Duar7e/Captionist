import Foundation

/// What the overlay draws: one finished block, at most two lines. Plain text only (D-23).
public struct CaptionState: Equatable, Sendable {
    public var lines: [String]

    public init(lines: [String] = []) { self.lines = lines }
    public static let empty = CaptionState()
    public var isEmpty: Bool { lines.allSatisfy(\.isEmpty) }
}

/// Line breaking for one subtitle (DISP-04).
public enum CaptionLines {
    /// One line, or two balanced lines split at a word (preferably after punctuation). Longer text
    /// still uses two lines; the view scales it down.
    public static func lines(_ text: String, maxChars: Int) -> [String] {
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
