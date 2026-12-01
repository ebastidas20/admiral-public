import Foundation

/// Work a tab started that runs beside its turn: a subagent (the `Agent` tool; `Task` in older
/// claudes), a command started with `run_in_background`, or a `Monitor`. What the Chat strip
/// above the composer lists while it runs.
///
/// Each source says only so much (Batch D findings F4/F5): a claude transcript (PTY tab) reports
/// every start and end, and a subagent's tokens at its end; claude-agent-acp (ACP tab) reports a
/// foreground subagent's start, calls and end but never its tokens, and only the LAUNCH of
/// background work — its end is never known (`endReported == false`) unless the agent speaks AIR
/// lifecycle updates (`AcpBackgroundTracker`).
public struct BackgroundItem: Identifiable, Hashable, Sendable {
    public enum Kind: String, Hashable, Sendable { case subagent, command, monitor }
    public enum Outcome: String, Hashable, Sendable { case done, failed, stopped }

    /// Where a row's activity can be read (`SessionManager.backgroundActivity`), decided by the
    /// producer that knows it.
    public enum Activity: Hashable, Sendable {
        /// An ACP subagent's calls, kept by the tab's `AcpBackgroundTracker`.
        case agentCalls
        /// A PTY subagent's own transcript in `dir` (`SubagentTranscript.path`).
        case sidechain(dir: String, agentID: String?)
        /// A command's output file on this Mac.
        case macFile(String)
        /// A command's output file in an ACP agent's environment, read through the tab's exec runner.
        case agentFile(String)
        /// Nothing to open (yet).
        case none
    }

    /// The tool_use id that started it.
    public let id: String
    public let kind: Kind
    /// The description, else the command; "Subagent" until a subagent's description arrives.
    public var title: String
    /// The subagent type, or the command line.
    public var detail: String?
    public var startedAt: Date
    /// When it ended — only ever as reported, never guessed.
    public var endedAt: Date?
    public var outcome: Outcome?
    /// Whether its source reports the end at all (false: ACP background work).
    public var endReported: Bool
    /// It runs on after the call that launched it returned.
    public var background: Bool
    /// The agent's own handle for it: the background task id, the subagent id, the monitor's task id.
    public var taskID: String?
    /// Tokens, only as reported (a finished PTY subagent).
    public var tokens: Int?
    /// Tool calls: as reported at the end, else counted as seen (an ACP subagent's calls).
    public var toolUses = 0
    /// The newest call it made, and when (ACP subagents).
    public var lastActivity: String?
    public var lastActivityAt: Date?
    /// A monitor's expiry (its `timeoutMs` from its start).
    public var expiresAt: Date?
    public var activity: Activity
    /// The user may hide it while it runs (`BackgroundWork.canDismiss`), decided by its producer:
    /// every ACP row, since even an AIR end rests on the agent's word (an end state it names
    /// otherwise, or an agent that died, leaves it running). Default: when its end is never reported.
    public var dismissable: Bool

    public init(id: String, kind: Kind, title: String, detail: String? = nil, startedAt: Date,
                endReported: Bool, background: Bool, activity: Activity = .none, dismissable: Bool? = nil) {
        self.id = id
        self.kind = kind
        self.title = title
        self.detail = detail
        self.startedAt = startedAt
        self.endReported = endReported
        self.background = background
        self.activity = activity
        self.dismissable = dismissable ?? !endReported
    }
}

/// What a background row opens on.
public enum BackgroundActivity: Equatable, Sendable {
    /// A subagent's calls, newest first.
    case calls([ActivityEntry])
    /// The tail of a command's output.
    case output(String)
    /// Why nothing can be shown.
    case unavailable(String)
}

/// The strip's rules: which rows show, and what each says.
public enum BackgroundWork {
    /// How long a finished row stays, showing how it ended.
    public static let linger: TimeInterval = 8

    /// When a monitor started at `start` with `timeoutMs` stops by itself. A persistent monitor
    /// never does — claude reports it as `timeoutMs: 0, persistent: true` — nor does one with no
    /// positive timeout. Both producers decide this here.
    public static func monitorExpiry(start: Date, timeoutMs: Double?, persistent: Bool?) -> Date? {
        guard persistent != true, let ms = timeoutMs, ms > 0 else { return nil }
        return start.addingTimeInterval(ms / 1000)
    }

    /// The rows at `now`, in start order: running ones, and ones that ended under `linger` ago.
    /// An expired monitor and a dismissed row are gone.
    public static func visible(_ items: [BackgroundItem], dismissed: Set<String>, now: Date) -> [BackgroundItem] {
        items.filter { item in
            guard !dismissed.contains(item.id) else { return false }
            if let ended = item.endedAt { return now.timeIntervalSince(ended) < linger }
            if let expires = item.expiresAt, now >= expires { return false }
            return true
        }
    }

    /// The strip offers to hide a row: one still running that its producer lets be hidden.
    public static func canDismiss(_ item: BackgroundItem) -> Bool {
        item.dismissable && item.endedAt == nil
    }

    /// Whether the strip must re-read the clock: some row is running (its elapsed time moves, a monitor
    /// may expire) or still lingering (it must go at `linger`). With none, nothing changes until the
    /// session publishes, so no timer is needed.
    public static func needsClock(_ items: [BackgroundItem], dismissed: Set<String>, now: Date) -> Bool {
        visible(items, dismissed: dismissed, now: now).contains { item in
            item.endedAt == nil || item.endedAt.map { now.timeIntervalSince($0) < linger } == true
        }
    }

    /// `45s`, `1m 12s`, `3h 03m` — whole seconds, for a label that ticks every second.
    public static func elapsed(_ seconds: TimeInterval) -> String {
        let s = max(0, Int(seconds))
        if s < 60 { return "\(s)s" }
        if s < 3600 { return "\(s / 60)m " + String(format: "%02ds", s % 60) }
        return "\(s / 3600)h " + String(format: "%02dm", s % 3600 / 60)
    }

    /// `840 tokens`, `72.3k tokens`, `1.2M tokens`.
    public static func tokenLabel(_ n: Int) -> String {
        if n < 1000 { return "\(n) tokens" }
        if n < 1_000_000 { return String(format: "%.1fk tokens", Double(n) / 1000) }
        return String(format: "%.1fM tokens", Double(n) / 1_000_000)
    }

    /// A row's trailing text at `now` — only what its source reported. Running: `1m 12s · 8 tool uses`.
    /// An end never reported: `started 12m 00s ago · last call 20s ago`. Ended: `done · 72.3k tokens
    /// · 7 tool uses · 1m 16s` (or `failed`, `stopped`).
    public static func status(_ item: BackgroundItem, now: Date) -> String {
        var parts: [String] = []
        if let ended = item.endedAt {
            parts.append((item.outcome ?? .done).rawValue)
            if let tokens = item.tokens { parts.append(tokenLabel(tokens)) }
            if item.toolUses > 0 { parts.append(uses(item.toolUses)) }
            parts.append(elapsed(ended.timeIntervalSince(item.startedAt)))
        } else if item.endReported {
            parts.append(elapsed(now.timeIntervalSince(item.startedAt)))
            if item.toolUses > 0 { parts.append(uses(item.toolUses)) }
        } else {
            parts.append("started \(elapsed(now.timeIntervalSince(item.startedAt))) ago")
            if let at = item.lastActivityAt { parts.append("last call \(elapsed(now.timeIntervalSince(at))) ago") }
        }
        return parts.joined(separator: " · ")
    }

    static func uses(_ n: Int) -> String { n == 1 ? "1 tool use" : "\(n) tool uses" }

    /// The output file a background command's first output names (claude's
    /// "Output is being written to: <path>.output"), or nil.
    public static func outputFile(in text: String) -> String? {
        guard let range = text.range(of: #"Output is being written to: (\S+?\.output)"#, options: .regularExpression)
        else { return nil }
        return String(text[range].dropFirst("Output is being written to: ".count))
    }
}
