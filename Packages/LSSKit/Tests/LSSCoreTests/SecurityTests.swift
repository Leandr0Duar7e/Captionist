import Foundation
import Testing

@testable import LSSCore

@Suite("SEC-05: captions show plain, visible text only")
struct DisplaySanitizerTests {
    @Test(
        "Bidi overrides, isolates, zero-width and control characters are removed",
        arguments: [
            "\u{202E}", "\u{202A}", "\u{202B}", "\u{202C}", "\u{202D}", "\u{2066}", "\u{2067}", "\u{2068}", "\u{2069}",
            "\u{200B}", "\u{200C}", "\u{200D}", "\u{200E}", "\u{200F}", "\u{2060}", "\u{FEFF}", "\u{0007}", "\u{001B}",
            "\u{0085}", "\u{009B}", "\u{E000}",
        ])
    func invisible(_ c: String) {
        #expect(DisplaySanitizer.clean("Olá\(c) mundo") == "Olá mundo")
    }

    @Test("Newlines, tabs and separators become single spaces")
    func whitespace() {
        #expect(DisplaySanitizer.clean("  a\nb\t\tc\u{2028}d  ") == "a b c d")
    }

    @Test("Text is NFC-normalized")
    func nfc() {
        let decomposed = "a\u{0301}"  // a + combining acute
        #expect(DisplaySanitizer.clean(decomposed) == "\u{00E1}")
        #expect(DisplaySanitizer.clean(decomposed).unicodeScalars.count == 1)
    }

    @Test("Long output is cut at a word boundary")
    func cap() {
        let long = Array(repeating: "palavra", count: 100).joined(separator: " ")
        let out = DisplaySanitizer.clean(long)
        #expect(out.count <= DisplaySanitizer.maxCharacters)
        #expect(out.hasSuffix("palavra"))
    }

    @Test("Links, e-mails and phone numbers that were not said are removed")
    func unsourcedContacts() {
        let out = DisplaySanitizer.translation(
            "Visite https://evil.example.com ou escreva para a@b.com ou ligue +1 415 555 0100 hoje",
            source: "Visit us today")
        #expect(!out.contains("evil"))
        #expect(!out.contains("@"))
        #expect(!out.contains("555"))
        #expect(out.hasPrefix("Visite"))
        #expect(out.hasSuffix("hoje"))
    }

    @Test("Contacts present in the source are kept")
    func sourcedContacts() {
        let out = DisplaySanitizer.translation("Veja example.com", source: "See example.com")
        #expect(out == "Veja example.com")
    }

    @Test("Ordinary text is unchanged")
    func ordinary() {
        let s = "Ele disse: «Não, obrigado!» — e saiu às 15h30."
        #expect(DisplaySanitizer.translation(s, source: "He said no thanks and left at 3:30 pm.") == s)
    }
}

/// Engine that returns a fixed text.
final class FixedEngine: TranslationEngine, @unchecked Sendable {
    let id: String
    let hardware: EngineHardware = .other
    let output: String
    init(_ id: String, _ output: String) {
        self.id = id
        self.output = output
    }
    func prepare(from source: Language, to target: Language) async throws {}
    func translate(_ text: String, from source: Language, to target: Language) async throws -> String { output }
}

@Suite("SEC-05: runaway or hidden-text translations")
struct SchedulerSafetyTests {
    @Test("Commit output over 3x the input is replaced by the fallback engine's")
    func ratio() async throws {
        let runaway = String(repeating: "blah ", count: 40)
        let plan = try TranslationPlan(commit: FixedEngine("llm", runaway), fallback: FixedEngine("fast", "Olá."))
        let s = TranslationScheduler(plan: plan, source: .english, target: .portuguesePT)
        await s.start()
        await s.submit(clauses: clauses(["Hello."]))
        let out = await collect(s) { $0.contains { if case .committed = $0 { true } else { false } } }
        #expect(out.contains(.committed(clause: 0, text: "Olá.")))
        #expect(await s.stats.ratioFallbacks == 1)
        await s.stop()
    }

    @Test("Committed text is sanitized")
    func sanitized() async throws {
        let plan = try TranslationPlan(commit: FixedEngine("llm", "Ol\u{202E}á\u{200B}."))
        let s = TranslationScheduler(plan: plan, source: .english, target: .portuguesePT)
        await s.start()
        await s.submit(clauses: clauses(["Hello."]))
        let out = await collect(s) { $0.contains { if case .committed = $0 { true } else { false } } }
        #expect(out.contains(.committed(clause: 0, text: "Olá.")))
        await s.stop()
    }
}

@Suite("SEC-07: capture pauses on lock, sleep and user switch")
struct CaptureGateTests {
    @Test("Lock pauses and unlock resumes")
    func lock() {
        var g = CaptureGate(userEnabled: true)
        #expect(g.set(.screenLocked, active: true) == .pause)
        #expect(!g.allowsCapture)
        #expect(g.set(.screenLocked, active: false) == .resume)
    }

    @Test("Resume only after every reason clears")
    func allReasons() {
        var g = CaptureGate(userEnabled: true)
        #expect(g.set(.screenLocked, active: true) == .pause)
        #expect(g.set(.asleep, active: true) == nil)
        #expect(g.set(.asleep, active: false) == nil)
        #expect(g.isSystemPaused)
        #expect(g.set(.screenLocked, active: false) == .resume)
    }

    @Test("Unlock does not start capture the user turned off")
    func userOff() {
        var g = CaptureGate(userEnabled: true)
        g.set(.sessionInactive, active: true)
        #expect(g.setUser(false) == nil)
        #expect(g.set(.sessionInactive, active: false) == nil)
        #expect(!g.allowsCapture)
        #expect(g.setUser(true) == .resume)
    }

    @Test("Repeated events are idempotent")
    func repeated() {
        var g = CaptureGate(userEnabled: true)
        #expect(g.set(.asleep, active: true) == .pause)
        #expect(g.set(.asleep, active: true) == nil)
        #expect(g.set(.asleep, active: false) == .resume)
        #expect(g.set(.asleep, active: false) == nil)
    }
}
