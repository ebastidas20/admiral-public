import Foundation

/// One row of a tab's Activity panel: a tool call or a hook notice.
public struct ActivityEntry: Identifiable, Equatable, Sendable {
    public enum Kind: Equatable, Sendable {
        case tool(ChatTool)
        case hook(String)
    }

    /// The call's tool_use id; `hook-<line>` for a notice (unique per transcript line).
    public var id: String
    /// When it started (the tool_use line) or was said.
    public var ts: String
    public var kind: Kind

    public init(id: String, ts: String, kind: Kind) {
        self.id = id
        self.ts = ts
        self.kind = kind
    }
}

/// What the Activity panel lists, read from the same transcript the Chat reads: every tool
/// call (from a claude transcript as from an ACP mirror, since only `ChatTool.id` keys it) and
/// every hook notice, newest first, after the last clear, at most `limit`.
public enum ChatActivity {
    /// How much of the transcript one read parses.
    public static let tailLines = 4000
    /// The most entries one read returns.
    public static let limit = 300

    /// The activity list for a timeline: tool calls and hook notices, newest first.
    public static func entries(_ events: [ChatEvent]) -> [ActivityEntry] {
        let start = events.lastIndex { $0.kind == .notice && $0.cleared } ?? events.startIndex
        var out: [ActivityEntry] = []
        for event in events[start...] {
            switch event.kind {
            case .tool:
                guard let tool = event.tool else { continue }
                out.append(ActivityEntry(id: tool.id, ts: event.ts, kind: .tool(tool)))
            case .hook:
                guard let text = event.text else { continue }
                out.append(ActivityEntry(id: "hook-\(abs(event.id ?? 0))", ts: event.ts, kind: .hook(text)))
            default:
                continue
            }
        }
        return Array(out.suffix(limit).reversed())
    }

    /// The entries of the transcript at `transcriptPath` (its last `tailLines`); empty when unreadable.
    public static func read(transcriptPath: String) -> [ActivityEntry] {
        entries(ChatHistory.transcriptEvents(path: transcriptPath, tail: tailLines, tools: true))
    }

    /// A call's run time: start to result, or start to `now` while it runs. Nil for a notice
    /// or an unreadable time.
    public static func duration(_ entry: ActivityEntry, now: Date = Date()) -> TimeInterval? {
        guard case let .tool(tool) = entry.kind, let start = ChatHistory.date(entry.ts) else { return nil }
        let end = tool.endedTS.flatMap(ChatHistory.date) ?? now
        return max(0, end.timeIntervalSince(start))
    }

    /// "0.4s", "42s", "3m 05s", "1h 02m".
    public static func durationLabel(_ seconds: TimeInterval) -> String {
        if seconds < 10 { return String(format: "%.1fs", seconds) }
        let whole = Int(seconds)
        if whole < 60 { return "\(whole)s" }
        if whole < 3600 { return "\(whole / 60)m " + String(format: "%02ds", whole % 60) }
        return "\(whole / 3600)h " + String(format: "%02dm", whole % 3600 / 60)
    }
}
