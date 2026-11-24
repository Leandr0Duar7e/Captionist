/// Decides whether capture may run (S8, SEC-07): only when the user has captions on and the Mac is
/// awake, unlocked, and this user's session is active. Pure, so it is unit-tested.
public struct CaptureGate: Sendable, Equatable {
    public enum SystemReason: String, Sendable, CaseIterable {
        case screenLocked, asleep, sessionInactive
    }

    public enum Transition: Sendable, Equatable {
        case pause, resume
    }

    public private(set) var userEnabled: Bool
    public private(set) var reasons: Set<SystemReason> = []

    public init(userEnabled: Bool) {
        self.userEnabled = userEnabled
    }

    public var allowsCapture: Bool { userEnabled && reasons.isEmpty }
    /// Locked, asleep or another user's session: no capture and no video offers.
    public var systemBlocked: Bool { !reasons.isEmpty }
    /// Paused by the system (not by the user): resumes on its own.
    public var isSystemPaused: Bool { userEnabled && !reasons.isEmpty }

    /// Returns the transition the app must perform, if any.
    @discardableResult
    public mutating func setUser(_ enabled: Bool) -> Transition? {
        update { $0.userEnabled = enabled }
    }

    @discardableResult
    public mutating func set(_ reason: SystemReason, active: Bool) -> Transition? {
        update {
            if active { $0.reasons.insert(reason) } else { $0.reasons.remove(reason) }
        }
    }

    private mutating func update(_ change: (inout CaptureGate) -> Void) -> Transition? {
        let before = allowsCapture
        change(&self)
        switch (before, allowsCapture) {
        case (true, false): return .pause
        case (false, true): return .resume
        default: return nil
        }
    }
}
