import Foundation

public enum SchedulerOutput: Equatable, Sendable {
    /// Final translation of a clause. Never changes afterwards (DISP-01).
    case committed(clause: Int, text: String)
    /// Provisional translation of all uncommitted text starting at clause `fromClause`.
    case draft(fromClause: Int, text: String)
}

/// Two-lane translation scheduler (D-16, port of `e2e_sim.py` `finals_worker` / `tail_worker`).
///
/// Commit lane: each closed clause translated exactly once, in order.
/// Draft lane: single-flight, newest request wins.
/// When the plan has no separate draft engine, one worker serves clauses before drafts.
public actor TranslationScheduler {
    public nonisolated let outputs: AsyncStream<SchedulerOutput>
    private let continuation: AsyncStream<SchedulerOutput>.Continuation

    private let plan: TranslationPlan
    nonisolated let planIsSplit: Bool
    private let source: Language
    private let target: Language
    private let deadline: Duration

    private var finals: [Clause] = []
    private var draftRequest: (fromClause: Int, text: String)?
    private var lastDraftText: String?
    private var commitWaiter: CheckedContinuation<Void, Never>?
    private var draftWaiter: CheckedContinuation<Void, Never>?
    private var workers: [Task<Void, Never>] = []
    private var stopped = false

    public private(set) var stats = Stats()

    public struct Stats: Sendable, Equatable {
        public var commits = 0
        public var drafts = 0
        public var droppedDrafts = 0
        public var deadlineFallbacks = 0
        public var maxPendingClauses = 0
    }

    public init(plan: TranslationPlan, source: Language, target: Language, deadline: Duration = .milliseconds(2500)) {
        self.plan = plan
        planIsSplit = plan.isSplit
        self.source = source
        self.target = target
        self.deadline = deadline
        (outputs, continuation) = AsyncStream.makeStream(of: SchedulerOutput.self, bufferingPolicy: .unbounded)
    }

    public func start() {
        guard workers.isEmpty else { return }
        if plan.isSplit {
            workers = [Task { await self.commitLoop(servesDrafts: false) }, Task { await self.draftLoop() }]
        } else {
            workers = [Task { await self.commitLoop(servesDrafts: true) }]
        }
    }

    public func stop() {
        stopped = true
        for worker in workers { worker.cancel() }
        workers = []
        commitWaiter?.resume()
        commitWaiter = nil
        draftWaiter?.resume()
        draftWaiter = nil
        continuation.finish()
    }

    /// Queues closed clauses for their single committed translation.
    public func submit(clauses: [Clause]) {
        let real = clauses.filter { $0.text.hasTranslatableContent }
        for c in clauses where !c.text.hasTranslatableContent {
            continuation.yield(.committed(clause: c.index, text: ""))  // MT-07: no engine call
        }
        guard !real.isEmpty else { return }
        finals.append(contentsOf: real)
        stats.maxPendingClauses = max(stats.maxPendingClauses, finals.count)
        wakeCommit()
    }

    /// Replaces the pending draft request (newest wins). Unchanged text is ignored.
    public func submitDraft(fromClause: Int, text: String) {
        guard text != lastDraftText else { return }
        lastDraftText = text
        guard text.hasTranslatableContent else { return }
        if draftRequest != nil { stats.droppedDrafts += 1 }
        draftRequest = (fromClause, text)
        if plan.isSplit { wakeDraft() } else { wakeCommit() }
    }

    // MARK: - Workers

    private func commitLoop(servesDrafts: Bool) async {
        while !stopped && !Task.isCancelled {
            if !finals.isEmpty {
                let clause = finals.removeFirst()
                let text = await translateWithDeadline(clause.text)
                stats.commits += 1
                continuation.yield(.committed(clause: clause.index, text: text))
            } else if servesDrafts, let req = draftRequest {
                draftRequest = nil
                if let out = try? await plan.commit.translate(req.text, from: source, to: target) {
                    stats.drafts += 1
                    continuation.yield(.draft(fromClause: req.fromClause, text: out))
                }
            } else {
                await withCheckedContinuation { commitWaiter = $0 }
            }
        }
    }

    private func draftLoop() async {
        guard let engine = plan.draft else { return }
        while !stopped && !Task.isCancelled {
            if let req = draftRequest {
                draftRequest = nil
                if let out = try? await engine.translate(req.text, from: source, to: target) {
                    stats.drafts += 1
                    continuation.yield(.draft(fromClause: req.fromClause, text: out))
                }
            } else {
                await withCheckedContinuation { draftWaiter = $0 }
            }
        }
    }

    /// Commit engine with a deadline; on timeout or error, the draft engine translates instead (MT-06).
    private func translateWithDeadline(_ text: String) async -> String {
        let commit = plan.commit
        let (source, target, deadline) = (self.source, self.target, self.deadline)
        let result = await withDeadline(deadline) { try await commit.translate(text, from: source, to: target) }
        if let result { return result }
        stats.deadlineFallbacks += 1
        if let fallback = plan.draft, let out = try? await fallback.translate(text, from: source, to: target) {
            return out
        }
        return ""
    }

    private func wakeCommit() {
        commitWaiter?.resume()
        commitWaiter = nil
    }

    private func wakeDraft() {
        draftWaiter?.resume()
        draftWaiter = nil
    }
}
