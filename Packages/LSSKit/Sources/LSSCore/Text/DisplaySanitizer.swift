import Foundation

/// Makes model output safe to show as a caption (S6, SEC-05).
///
/// Removes invisible and direction-changing characters (Trojan Source bidi overrides and isolates,
/// zero-width characters, C0/C1 controls), normalizes to NFC, collapses whitespace, caps the length,
/// and removes URLs, e-mail addresses and phone numbers that were not said in the source.
public enum DisplaySanitizer {
    /// Upper bound for one caption text (two 120-character lines).
    public static let maxCharacters = 240

    public static func clean(_ text: String) -> String {
        var scalars = String.UnicodeScalarView()
        for s in text.precomposedStringWithCanonicalMapping.unicodeScalars {
            switch s.properties.generalCategory {
            case .control, .format, .privateUse, .surrogate, .unassigned:
                // Tabs and newlines become spaces; everything else in these categories is dropped.
                if s == "\n" || s == "\t" || s == "\r" { scalars.append(" ") }
            case .lineSeparator, .paragraphSeparator:
                scalars.append(" ")
            default:
                scalars.append(s)
            }
        }
        let collapsed = String(scalars).split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return cap(collapsed)
    }

    /// Cuts at the last word boundary within `maxCharacters`.
    static func cap(_ text: String) -> String {
        guard text.count > maxCharacters else { return text }
        let head = text.prefix(maxCharacters)
        if let space = head.lastIndex(of: " ") { return String(head[..<space]) }
        return String(head)
    }

    private static let detector = try? NSDataDetector(
        types: NSTextCheckingResult.CheckingType.link.rawValue | NSTextCheckingResult.CheckingType.phoneNumber.rawValue)
    private static let email = try? NSRegularExpression(
        pattern: #"[A-Z0-9._%+-]+@[A-Z0-9.-]+\.[A-Z]{2,}"#, options: [.caseInsensitive])

    /// Removes links, e-mail addresses and phone numbers from `output` unless the source contains them.
    /// Detection only: nothing is ever opened or made clickable.
    public static func removeUnsourcedContacts(_ output: String, source: String) -> String {
        let ns = output as NSString
        let full = NSRange(location: 0, length: ns.length)
        var ranges = detector?.matches(in: output, range: full).map(\.range) ?? []
        ranges += email?.matches(in: output, range: full).map(\.range) ?? []
        guard !ranges.isEmpty else { return output }
        let src = normalized(source)
        let drop = ranges.filter { !src.contains(normalized(ns.substring(with: $0))) }
        guard !drop.isEmpty else { return output }
        let result = NSMutableString(string: output)
        for r in drop.sorted(by: { $0.location > $1.location }) where r.location + r.length <= result.length {
            result.replaceCharacters(in: r, with: "")
        }
        return (result as String).split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    /// Lowercased, letters and digits only, so "555 12 34" in speech matches "555-1234" in output.
    static func normalized(_ s: String) -> String {
        String(s.lowercased().unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }.map(Character.init))
    }

    /// Full S6 pass for a translation: clean, then drop contacts not present in the source.
    public static func translation(_ output: String, source: String) -> String {
        removeUnsourcedContacts(clean(output), source: source)
    }
}
