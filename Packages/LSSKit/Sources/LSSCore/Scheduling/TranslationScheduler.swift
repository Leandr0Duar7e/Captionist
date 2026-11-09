import Foundation

public enum SchedulerOutput: Equatable, Sendable {
    /// Final translation of a block. Never changes afterwards (DISP-01).
    case committed(clause: Int, text: String)
}

/// Translates each closed block exactly once, in order, with a deadline (D-31; port of
/// `e2e_sim.py` `finals_worker`). Nothing provisional is translated or shown.
public actor TranslationScheduler {
    public nonisolated let outputs: AsyncStream<SchedulerOutput>
    private let continuation: AsyncStream<SchedulerOutput>.Continuation

    private let plan: TranslationPlan
    private let source: Language
    private let target: Language
    private let deadline: Duration

    private var finals: [Clause] = []
    /// Background translation (D-33): newest request, and raw results keyed by the exact source text.
    /// In memory only, never logged or shown until a block with exactly this text closes.
    private var speculation: String?
    private var speculated: [String: String] = [:]
    private var commitWaiter: CheckedContinuation<Void, Never>?
    private var workers: [Task<Void, Never>] = []
    private var stopped = false

    public private(set) var stats = Stats()

    public struct Stats: Sendable, Equatable {
        public var commits = 0
        public var speculations = 0
        public var speculationHits = 0
        public var deadlineFallbacks = 0
        /// Commit outputs dropped for being more than 3× the input length (S6).
        public var ratioFallbacks = 0
        public var maxPendingClauses = 0
    }

    public init(plan: TranslationPlan, source: Language, target: Language, deadline: Duration = .milliseconds(2500)) {
        self.plan = plan
        self.source = source
        self.target = target
        self.deadline = deadline
        (outputs, continuation) = AsyncStream.makeStream(of: SchedulerOutput.self, bufferingPolicy: .unbounded)
    }

    public func start() {
        guard workers.isEmpty else { return }
        workers = [Task { await self.commitLoop() }]
    }

    public func stop() {
        stopped = true
        speculation = nil
        speculated.removeAll()
        for worker in workers { worker.cancel() }
        workers = []
        commitWaiter?.resume()
        commitWaiter = nil
        continuation.finish()
    }

    /// Queues closed blocks for their single translation.
    public func submit(clauses: [Clause]) {
        for c in clauses {
            if c.text.hasTranslatableContent {
                finals.append(c)
            } else {
                continuation.yield(.committed(clause: c.index, text: ""))  // MT-07: no engine call
            }
        }
        stats.maxPendingClauses = max(stats.maxPendingClauses, finals.count)
        commitWaiter?.resume()
        commitWaiter = nil
    }

    /// Translates `text` in the background if nothing else is waiting. The result is used only by
    /// a block whose text is exactly `text`, and it is sanitized against that block then (S6).
    public func speculate(_ text: String) {
        guard text.hasTranslatableContent, speculated[text] == nil, finals.isEmpty else { return }
        speculation = text
        commitWaiter?.resume()
        commitWaiter = nil
    }

    // MARK: - Worker

    private func commitLoop() async {
        while !stopped && !Task.isCancelled {
            if !finals.isEmpty {
                let clause = finals.removeFirst()
                let text: String
                if let raw = speculated.removeValue(forKey: clause.text), let out = displayable(raw, clause.text) {
                    stats.speculationHits += 1
                    text = out
                } else {
                    text = await translateWithDeadline(clause.text)
                }
                stats.commits += 1
                continuation.yield(.committed(clause: clause.index, text: text))
            } else if let text = speculation {
                speculation = nil
                stats.speculations += 1
                let (commit, source, target) = (plan.commit, self.source, self.target)
                let raw = await withDeadline(deadline) { try await commit.translate(text, from: source, to: target) }
                if let raw {
                    if speculated.count >= 4 { speculated.removeAll() }
                    speculated[text] = raw
                }
            } else {
                await withCheckedContinuation { commitWaiter = $0 }
            }
        }
    }

    /// Commit engine with a deadline; on timeout, error or runaway output, the draft engine translates
    /// instead (MT-06, S6).
    private func translateWithDeadline(_ text: String) async -> String {
        let commit = plan.commit
        let (source, target, deadline) = (self.source, self.target, self.deadline)
        let result = await withDeadline(deadline) { try await commit.translate(text, from: source, to: target) }
        if let result {
            if let out = displayable(result, text) { return out }
            stats.ratioFallbacks += 1
        } else {
            stats.deadlineFallbacks += 1
        }
        if let fallback = plan.draft,
            let out = displayable(try? await fallback.translate(text, from: source, to: target), text)
        {
            return out
        }
        return ""
    }

    /// Sanitized output, or nil when it is missing or more than 3× the input (an LLM running on).
    nonisolated func displayable(_ output: String?, _ input: String) -> String? {
        guard let output else { return nil }
        let clean = DisplaySanitizer.translation(output, source: input)
        guard clean.count <= Self.maxRatio * max(input.count, 8) else { return nil }
        return clean
    }

    static let maxRatio = 3
}
