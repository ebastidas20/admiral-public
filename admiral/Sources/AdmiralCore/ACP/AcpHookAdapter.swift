import Foundation

/// Admiral's hook features for an ACP tab, run in-process. An ACP agent takes no `--settings`
/// file, so nothing would ever run `admiral-hook`; instead the controller calls this at the
/// equivalent moments, and each call builds the payload claude would have sent and hands it to
/// the same `HookDispatcher` arm. Nothing here decides anything an arm decides — it only maps
/// ACP moments onto hook events and reads back the dispatcher's wire JSON.
///
/// | ACP moment | Hook event |
/// |---|---|
/// | a prompt about to go out | `UserPromptSubmit` → `additionalContext` prepended |
/// | `end_turn` | `Stop` → a block's `reason` is the follow-up prompt |
/// | an `edit` tool call completed, with locations | `PostToolUse` (`Edit`, per path) |
/// | an `execute` tool call completed | `PostToolUse` (`Bash`, its command) |
/// | either, on a subagent's own session (AIR) | `PostToolUse`, as above (`onChildToolCall`) |
/// | `compaction_update` | `SessionStart` `source: "compact"` |
///
/// `session_id` is the tab's local `claudeSessionID` (what goals and the reminder marker key
/// on); `token` is the tab's bridge token (`sessions/<token>/`). PostToolUse needs git where
/// the files are, so it runs only with a `runner` (nil = skipped).
public struct AcpHookAdapter: AcpTurnHooks {
    private let base: URL
    private let token: String
    private let sessionID: String
    private let cwd: String
    private let runner: CommandRunner?
    private let transcriptPath: String?
    private let edits: EditTracker
    /// Each subagent's calls, by its session id (a re-wake's `:generation:N` dropped): its own
    /// shell, so its `cd`s never move the tab's.
    private let childEdits: ChildEdits

    public init(base: URL, token: String, sessionID: String, cwd: String, runner: CommandRunner?,
                transcriptPath: String? = nil) {
        self.base = base
        self.token = token
        self.sessionID = sessionID
        self.cwd = cwd
        self.runner = runner
        self.transcriptPath = transcriptPath
        self.edits = EditTracker(tabCwd: cwd)
        self.childEdits = ChildEdits(tabCwd: cwd)
    }

    /// UserPromptSubmit: returns the prompt text to send (additionalContext prepended, separated by "\n\n").
    public func beforePrompt(_ text: String) async -> String {
        let out = await dispatch("UserPromptSubmit", ["prompt": text])
        let specific = Self.object(out)?["hookSpecificOutput"] as? [String: Any]
        guard let context = specific?["additionalContext"] as? String, !context.isEmpty else { return text }
        return context + "\n\n" + text
    }

    /// Stop: returns the follow-up prompt the dispatcher's block asks for, or nil.
    public func afterTurn(lastAssistantMessage: String) async -> String? {
        let out = await dispatch("Stop", ["last_assistant_message": lastAssistantMessage,
                                          "stop_hook_active": false])
        guard let obj = Self.object(out), obj["decision"] as? String == "block",
              let reason = obj["reason"] as? String, !reason.isEmpty else { return nil }
        return reason
    }

    /// An `edit` tool call that completed → PostToolUse `Edit` for each of its paths, once; an
    /// `execute` one → PostToolUse `Bash` with its command (`ShellTouch` decides if it counts).
    /// The kind, the locations and the status can each arrive on the call or a later update,
    /// in either order (the controller hands each to its own Task), so they are merged by id.
    /// The agent's shell keeps its `cd` between calls, so an `execute` starts where the last
    /// completed one left it — that is the payload's `cwd`.
    public func onToolCall(_ update: AcpUpdate) async {
        await record(update, in: edits)
    }

    /// A subagent's call (AIR: on its own session): the same PostToolUse, in its own shell.
    public func onChildToolCall(_ session: String, _ update: AcpUpdate) async {
        await record(update, in: childEdits.tracker(AcpBackgroundTracker.subagentRow(session)))
    }

    private func record(_ update: AcpUpdate, in edits: EditTracker) async {
        guard let runner else { return }
        let records: [EditTracker.Record]
        switch update {
        case let .toolCall(id, _, kind, status, rawInput, locations):
            records = edits.merge(id: id, kind: kind, status: status, locations: locations, rawInput: rawInput)
        case let .toolCallUpdate(id, status, _, locations, rawInput, _):
            records = edits.merge(id: id, kind: nil, status: status, locations: locations, rawInput: rawInput)
        default:
            return
        }
        guard !records.isEmpty else { return }
        let payloads = records.map {
            payload("PostToolUse", ["tool_name": $0.tool, "tool_input": $0.input, "cwd": $0.cwd ?? cwd])
        }
        let (base, token) = (base, token)
        // git may be a `docker exec` away: run it off the cooperative pool.
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            DispatchQueue.global(qos: .utility).async {
                // The PostToolUse arm itself, with the runner the dispatcher has no slot for.
                for p in payloads { PostToolUseHandler.handle(payload: p, base: base, token: token, runner: runner) }
                done.resume()
            }
        }
    }

    /// Compaction dropped the earlier reminder from context: SessionStart `compact` forgets it.
    public func onCompaction() async {
        _ = await dispatch("SessionStart", ["source": "compact"])
    }

    // MARK: - Payloads

    private func dispatch(_ event: String, _ fields: [String: Any]) async -> String? {
        await HookDispatcher.handle(cliType: "claude", event: event, payload: payload(event, fields),
                                    base: base, token: token)
    }

    private func payload(_ event: String, _ fields: [String: Any]) -> Data {
        var obj: [String: Any] = ["hook_event_name": event, "session_id": sessionID, "cwd": cwd]
        if let transcriptPath { obj["transcript_path"] = transcriptPath }
        obj.merge(fields) { _, new in new }
        return (try? JSONSerialization.data(withJSONObject: obj)) ?? Data("{}".utf8)
    }

    private static func object(_ json: String?) -> [String: Any]? {
        json.flatMap { (try? JSONSerialization.jsonObject(with: Data($0.utf8))) as? [String: Any] }
    }
}

/// One `EditTracker` per subagent session, each starting in the tab folder.
private final class ChildEdits: @unchecked Sendable {
    private let lock = NSLock()
    private var trackers: [String: EditTracker] = [:]
    private let tabCwd: String

    init(tabCwd: String) { self.tabCwd = tabCwd }

    func tracker(_ session: String) -> EditTracker {
        lock.withLock {
            if let known = trackers[session] { return known }
            let made = EditTracker(tabCwd: tabCwd)
            trackers[session] = made
            return made
        }
    }
}

/// Per-tool-call state for `onToolCall`: what is known so far, and whether it was recorded;
/// plus the one shell's running directory, which each completed `execute` moves in the order
/// the completions land.
private final class EditTracker: @unchecked Sendable {
    /// `cwd`: where the call started, when it is not the tab folder.
    typealias Record = (tool: String, input: [String: Any], cwd: String?)
    private struct Call {
        var kind: String?
        var completed = false
        var locations: [String] = []
        var command: String?
        var recorded = false
    }
    private let lock = NSLock()
    private var calls: [String: Call] = [:]
    private let tabCwd: String
    /// Where the agent's shell is now; an unknown `cd` falls back to the tab folder.
    private var shellDir: String

    init(tabCwd: String) {
        self.tabCwd = tabCwd
        self.shellDir = tabCwd
    }

    /// Folds an event in; returns what to record now (empty unless this event made the call a
    /// completed edit with locations, or a completed execute with a command, for the first time).
    func merge(id: String, kind: String?, status: String?, locations: [String],
               rawInput: JSONValue?) -> [Record] {
        lock.withLock {
            var call = calls[id] ?? Call()
            if let kind { call.kind = kind }
            if status == "completed" { call.completed = true }
            for path in locations where !call.locations.contains(path) { call.locations.append(path) }
            if let command = rawInput?["command"]?.stringValue, !command.isEmpty { call.command = command }
            defer { calls[id] = call }
            guard !call.recorded, call.completed else { return [] }
            if call.kind == "edit", !call.locations.isEmpty {
                call.recorded = true
                return call.locations.map { ("Edit", ["file_path": $0], nil) }
            }
            if call.kind == "execute", let command = call.command {
                call.recorded = true
                let start = shellDir
                shellDir = ShellTouch.scan(command: command, cwd: start).endDir ?? tabCwd
                return [("Bash", ["command": command], start)]
            }
            return []
        }
    }
}
