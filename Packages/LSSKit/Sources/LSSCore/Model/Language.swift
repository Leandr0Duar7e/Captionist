import Foundation

/// A language the app can listen to or translate into (D-04, D-05).
public enum Language: String, CaseIterable, Codable, Sendable, Hashable {
    case english = "en"
    case portugueseBR = "pt-BR"
    case portuguesePT = "pt-PT"
    case swedish = "sv"

    /// Two-letter code without a region, as the ASR engines expect it.
    public var baseCode: String {
        switch self {
        case .english: "en"
        case .portugueseBR, .portuguesePT: "pt"
        case .swedish: "sv"
        }
    }

    /// Locale identifier (language + region), the one table engines use for language codes.
    public var localeCode: String {
        switch self {
        case .english: "en-US"
        case .portugueseBR: "pt-BR"
        case .portuguesePT: "pt-PT"
        case .swedish: "sv-SE"
        }
    }

    /// Lenient parse for command-line tools: "en", "en-US", "pt-PT", "pt_br", "sv-SE"…
    public init?(code: String) {
        let c = code.replacingOccurrences(of: "_", with: "-").lowercased()
        guard
            let l = Language.allCases.first(where: { $0.rawValue.lowercased() == c || $0.localeCode.lowercased() == c })
                ?? (c == "pt" ? .portuguesePT : Language.allCases.first(where: { $0.baseCode == c }))
        else { return nil }
        self = l
    }

    /// English name, as the MLX prompt templates expect it.
    public var englishName: String {
        switch self {
        case .english: "English"
        case .portugueseBR, .portuguesePT: "Portuguese"
        case .swedish: "Swedish"
        }
    }

    public var displayName: String {
        switch self {
        case .english: "English"
        case .portugueseBR: "Portuguese (Brazil)"
        case .portuguesePT: "Portuguese (Portugal)"
        case .swedish: "Swedish"
        }
    }

    /// Same spoken language, ignoring the variant: source = target means transcribe-only (D-08).
    public func isSameLanguage(as other: Language) -> Bool { baseCode == other.baseCode }
}

/// What the overlay shows.
public enum CaptionMode: Equatable, Sendable {
    case transcribe
    case translate(to: Language)

    /// Transcribe-only is forced when source and target are the same language (MODE-04).
    public static func resolve(source: Language, target: Language?) -> CaptionMode {
        guard let target, !target.isSameLanguage(as: source) else { return .transcribe }
        return .translate(to: target)
    }
}
