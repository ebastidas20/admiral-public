import Foundation

/// Decides which tabs go to sleep: their claude is stopped to free its memory, and the tab
/// stays in the list until the user wakes it (`SessionManager.awake`), which resumes the same
/// conversation. Pure — `now` and the open-goals set are parameters — like `IdleReapPolicy`.
public enum TabSleepPolicy {
    /// Settings → Sessions, "Sleep after (hours)".
    public static let defaultHours = 24
    /// The setting cannot go below this: an hour.
    public static let minimumHours = 1

    /// Seconds of inactivity before a tab sleeps, for a setting of `hours` — clamped to at least
    /// `minimumHours`, so a 0 or a fraction can never put tabs to sleep within minutes.
    public static func threshold(hours: Double) -> TimeInterval {
        let h = hours.isFinite ? max(hours, Double(minimumHours)) : Double(defaultHours)
        return h * 3600
    }

    /// Tabs to put to sleep: a Claude tab in a terminal (not bash, not ACP, not scratch — those
    /// the scratch reaper closes), awake, not selected, not working (`busy`), not waiting on the
    /// user (`needsAttention`), no open goals, and with no activity for `threshold`. Activity is
    /// output, programmatic input or typing (`lastActivityAt`), else the spawn time; a tab with
    /// neither never sleeps.
    public static func sleepable(
        sessions: [AgentSession], selectedID: UUID?, withOpenGoals: Set<UUID>, now: Date,
        threshold: TimeInterval
    ) -> [UUID] {
        sessions.filter { s in
            guard canSleep(s), !s.asleep, !s.neverSleeps, s.id != selectedID, s.status != .busy,
                  !s.needsAttention, !withOpenGoals.contains(s.id) else { return false }
            guard let last = s.lastActivityAt ?? s.spawnedAt else { return false }
            return now.timeIntervalSince(last) >= threshold
        }.map(\.id)
    }

    /// Whether this kind of tab can sleep at all: only a managed Claude tab in a terminal can be
    /// resumed from its transcript on waking.
    public static func canSleep(_ s: AgentSession) -> Bool {
        guard !s.scratch, s.claudeSessionID != nil, case .pty = s.backend else { return false }
        return s.agentType.defaultArgs.contains { $0.contains(SessionManager.sessionIDPlaceholder) }
    }
}
