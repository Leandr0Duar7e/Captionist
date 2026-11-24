import Foundation
import LSSCore
import Translation

/// Apple Translation in its system service (D-17): `.highFidelity` translates most pairs, `.lowLatency`
/// is the PT→EN fallback (D-40).
/// Its pt-PT `.lowLatency` output is Brazilian, and `.lowLatency` has no Swedish (ENGINES.md).
public final class AppleTranslationEngine: TranslationEngine, @unchecked Sendable {
    public enum Mode: String, Sendable { case lowLatency, highFidelity }

    public let mode: Mode
    public var id: String { "apple-\(mode.rawValue)" }
    public let hardware = EngineHardware.appleTranslation
    private let sessions = SessionStore()

    public init(mode: Mode) {
        self.mode = mode
    }

    public func prepare(from source: Language, to target: Language) async throws {
        _ = try await translate("Hello.", from: source, to: target)
    }

    public func translate(_ text: String, from source: Language, to target: Language) async throws -> String {
        try await sessions.translate(
            text, source: Self.locale(source, isSource: true),
            target: Self.locale(target, isSource: false), mode: mode)
    }

    /// Source Portuguese uses pt-BR, as on the bench; targets keep their variant.
    static func locale(_ l: Language, isSource: Bool) -> Locale.Language {
        switch l {
        case .portugueseBR,
            .portuguesePT where isSource:
            Locale.Language(identifier: "pt-BR")
        default: Locale.Language(identifier: l.rawValue)
        }
    }

    /// Whether the pair's language assets are installed (MT-08).
    public static func isInstalled(from source: Language, to target: Language) async -> Bool {
        let status = await LanguageAvailability().status(
            from: locale(source, isSource: true), to: locale(target, isSource: false))
        return status == .installed
    }
}

/// One warm session per pair and mode.
private actor SessionStore {
    private var sessions: [String: TranslationSession] = [:]

    func translate(
        _ text: String, source: Locale.Language, target: Locale.Language,
        mode: AppleTranslationEngine.Mode
    ) async throws -> String {
        nonisolated(unsafe) let s = session(source: source, target: target, mode: mode)
        return try await s.translate(text).targetText
    }

    private func session(source: Locale.Language, target: Locale.Language, mode: AppleTranslationEngine.Mode)
        -> TranslationSession
    {
        let key = "\(source.minimalIdentifier)->\(target.minimalIdentifier)"
        if let s = sessions[key] { return s }
        let s =
            switch mode {
            case .lowLatency:
                TranslationSession(installedSource: source, target: target, preferredStrategy: .lowLatency)
            case .highFidelity:
                TranslationSession(installedSource: source, target: target, preferredStrategy: .highFidelity)
            }
        sessions[key] = s
        return s
    }
}
