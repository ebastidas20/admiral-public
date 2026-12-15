import Foundation

/// A claude transcript's background work (a PTY tab), folded from the bytes appended since the
/// last read. claude reports all of it: a subagent's or background command's start (its
/// `tool_use`, then its result's `toolUseResult`), and its end (a foreground subagent's result,
/// a background task's `<task-notification>` naming its `tool-use-id` or `task-id`).
public struct TranscriptBackgroundFolder: Sendable {
    public let transcriptPath: String
    public private(set) var items: [BackgroundItem] = []
    /// The conversation's context as its last request carried it (`ClaudeTranscriptUsage.context`),
    /// read from the same appended bytes: the tab's `contextUsage`. Nil until a request is read.
    public var context: ContextUsage? { contextTracker.context }
    private var contextTracker = ClaudeTranscriptUsage.ContextTracker()
    /// Bytes of the transcript already folded.
    public private(set) var offset: UInt64 = 0
    /// The session's subagent transcripts: `<transcript minus .jsonl>/subagents`.
    private let subagentsDir: String
    /// TaskStop calls waiting for their result: call id → the task it stops. Dropped on the result.
    private var stops: [(call: String, task: String)] = []
    /// Which file `offset` belongs to (its inode): a replaced file starts over.
    private var fileID: UInt64?
    /// Set by anything that changes a row; `fold` reports and clears it.
    private var touched = false
    /// More rows than this drop the oldest ended ones (then the oldest) — a long session's bound.
    static let maxItems = 64
    private static let maxStops = 16
    /// The first read of a long transcript starts this far from its end.
    static let initialWindow: UInt64 = 4 << 20

    public init(transcriptPath: String) {
        self.transcriptPath = transcriptPath
        subagentsDir = (transcriptPath as NSString).deletingPathExtension + "/subagents"
    }

    /// Folds what was appended to `path` since the last read, whole lines only: a line still
    /// being written waits for the next read. A first read of a file longer than `initialWindow`
    /// starts at the first line inside it; a file that shrank or was replaced starts over.
    /// Returns whether any row changed.
    @discardableResult
    public mutating func read(path: String) -> Bool {
        guard let handle = FileHandle(forReadingAtPath: path) else { return false }
        defer { try? handle.close() }
        let id = (try? FileManager.default.attributesOfItem(atPath: path))?[.systemFileNumber] as? UInt64
        guard let size = try? handle.seekToEnd() else { return false }
        var changed = false
        if size < offset || (fileID != nil && id != fileID) { changed = reset() }
        fileID = id
        guard size > offset else { return changed }
        var start = offset
        let skipPartial = offset == 0 && size > Self.initialWindow
        if skipPartial { start = size - Self.initialWindow }
        guard (try? handle.seek(toOffset: start)) != nil, var data = try? handle.readToEnd() else { return changed }
        if skipPartial {
            guard let newline = data.firstIndex(of: 0x0A) else {
                offset = size  // nothing whole inside the window: the next read starts at the end
                return changed
            }
            start += UInt64(data.distance(from: data.startIndex, to: newline) + 1)
            data = data[data.index(after: newline)...]
        }
        guard let last = data.lastIndex(of: 0x0A) else { return changed }
        let complete = data[data.startIndex...last]
        offset = start + UInt64(complete.count)
        return fold(Data(complete)) || changed
    }

    /// Folds whole lines (each ends in a newline; a trailing partial line is ignored). Returns
    /// whether any row changed.
    @discardableResult
    public mutating func fold(_ data: Data) -> Bool {
        touched = false
        for line in data.split(separator: 0x0A) {
            guard let obj = (try? JSONSerialization.jsonObject(with: Data(line))) as? [String: Any] else { continue }
            apply(obj)
        }
        return touched
    }

    /// Drops rows nobody will show again: ended longer ago than `BackgroundWork.linger`, or a
    /// monitor past its expiry. Returns whether any row went.
    @discardableResult
    public mutating func prune(now: Date) -> Bool {
        let before = items.count
        items.removeAll { item in
            if let ended = item.endedAt { return now.timeIntervalSince(ended) >= BackgroundWork.linger }
            return item.expiresAt.map { now >= $0 } ?? false
        }
        return items.count != before
    }

    /// Open rows that started before `cutoff` end `stopped` at `now`: claude's process they ran under
    /// is gone (it exited, or was relaunched with `--resume`), and a dead process sends no
    /// `<task-notification>`. Returns whether any row changed.
    @discardableResult
    public mutating func stopOpen(startedBefore cutoff: Date, now: Date) -> Bool {
        var changed = false
        for i in items.indices where items[i].endedAt == nil && items[i].startedAt < cutoff {
            end(i, .stopped, at: now)
            changed = true
        }
        return changed
    }

    private mutating func reset() -> Bool {
        let had = !items.isEmpty
        items = []
        stops = []
        offset = 0
        contextTracker = ClaudeTranscriptUsage.ContextTracker()
        return had
    }

    private mutating func append(_ item: BackgroundItem) {
        items.append(item)
        touched = true
        guard items.count > Self.maxItems else { return }
        items.remove(at: items.firstIndex { $0.endedAt != nil } ?? 0)
    }

    // MARK: - Lines

    private mutating func apply(_ obj: [String: Any]) {
        // A subagent's own lines (older claudes wrote them here) are its activity, not rows.
        guard obj["isSidechain"] as? Bool != true else { return }
        let ts = (obj["timestamp"] as? String).flatMap(ChatHistory.date) ?? Date()
        let content = (obj["message"] as? [String: Any])?["content"]
        switch obj["type"] as? String {
        case "assistant":
            if let reading = ClaudeTranscriptUsage.context(obj) { contextTracker.read(reading) }
            for block in content as? [[String: Any]] ?? [] where block["type"] as? String == "tool_use" {
                started(block, at: ts)
            }
        case "user":
            if let text = content as? String { notified(text, at: ts) }
            for block in content as? [[String: Any]] ?? [] {
                switch block["type"] as? String {
                case "text":
                    if let text = block["text"] as? String { notified(text, at: ts) }
                case "tool_result":
                    guard let id = block["tool_use_id"] as? String else { continue }
                    returned(id, result: obj["toolUseResult"] as? [String: Any] ?? [:], text: Self.text(of: block),
                             isError: block["is_error"] as? Bool == true, at: ts)
                default: continue
                }
            }
        default:
            break
        }
    }

    private mutating func started(_ block: [String: Any], at ts: Date) {
        guard let id = block["id"] as? String, let name = block["name"] as? String else { return }
        let input = block["input"] as? [String: Any] ?? [:]
        let description = (input["description"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        let command = input["command"] as? String
        switch name {
        case "Agent", "Task":
            append(BackgroundItem(
                id: id, kind: .subagent, title: description ?? "Subagent", detail: input["subagent_type"] as? String,
                startedAt: ts, endReported: true, background: input["run_in_background"] as? Bool == true,
                activity: .sidechain(dir: subagentsDir, agentID: nil)))
        case "Bash" where input["run_in_background"] as? Bool == true:
            append(BackgroundItem(id: id, kind: .command, title: description ?? command ?? "Background command",
                                        detail: command, startedAt: ts, endReported: true, background: true))
        case "Monitor":
            var item = BackgroundItem(id: id, kind: .monitor, title: description ?? "Monitor", detail: command,
                                      startedAt: ts, endReported: true, background: true)
            item.expiresAt = BackgroundWork.monitorExpiry(
                start: ts, timeoutMs: input["timeout_ms"] as? Double, persistent: input["persistent"] as? Bool)
            append(item)
        case "TaskStop":
            if let task = input["task_id"] as? String ?? input["shell_id"] as? String {
                if stops.count >= Self.maxStops { stops.removeFirst() }
                stops.append((id, task))
            }
        default:
            break
        }
    }

    private mutating func returned(_ id: String, result r: [String: Any], text: String, isError: Bool, at ts: Date) {
        if let at = stops.firstIndex(where: { $0.call == id }) {
            let task = stops.remove(at: at).task
            if !isError, let i = items.firstIndex(where: { $0.taskID == task && $0.endedAt == nil }) {
                end(i, .stopped, at: ts)
            }
            return
        }
        guard let i = items.firstIndex(where: { $0.id == id }), items[i].endedAt == nil else { return }
        touched = true
        if isError { return end(i, .failed, at: ts) }
        switch items[i].kind {
        case .subagent:
            if let agentID = (r["agentId"] as? String).flatMap({ SubagentTranscript.isValidID($0) ? $0 : nil }) {
                items[i].taskID = agentID
                items[i].activity = .sidechain(dir: subagentsDir, agentID: agentID)
            }
            if r["status"] as? String == "async_launched" || r["isAsync"] as? Bool == true {
                items[i].background = true
            } else {
                items[i].tokens = r["totalTokens"] as? Int
                if let uses = r["totalToolUseCount"] as? Int { items[i].toolUses = uses }
                end(i, .done, at: ts)
            }
        case .command:
            items[i].taskID = r["backgroundTaskId"] as? String
            if let file = BackgroundWork.outputFile(in: text) { items[i].activity = .macFile(file) }
        case .monitor:
            items[i].taskID = r["taskId"] as? String
            items[i].expiresAt = BackgroundWork.monitorExpiry(
                start: items[i].startedAt, timeoutMs: r["timeoutMs"] as? Double, persistent: r["persistent"] as? Bool)
        }
    }

    /// `<task-notification>`: the end of the task it names, with what it used. A monitor's
    /// event (any other status) only says it is still alive.
    private mutating func notified(_ text: String, at ts: Date) {
        guard text.contains("<task-notification>") else { return }
        let toolUse = TaskNotification.tag("tool-use-id", in: text)
        let task = TaskNotification.tag("task-id", in: text)
        guard let i = items.firstIndex(where: { $0.id == toolUse || (task != nil && $0.taskID == task) })
        else { return }
        touched = true
        if let usage = TaskNotification.tag("usage", in: text) {
            items[i].tokens = Self.number("subagent_tokens", in: usage) ?? Self.number("total_tokens", in: usage)
                ?? items[i].tokens
            if let uses = Self.number("tool_uses", in: usage) { items[i].toolUses = uses }
        }
        switch TaskNotification.tag("status", in: text) ?? "completed" {
        case "completed": end(i, .done, at: ts)
        case "failed": end(i, .failed, at: ts)
        case "killed", "stopped", "cancelled": end(i, .stopped, at: ts)
        default: items[i].lastActivityAt = ts
        }
    }

    private mutating func end(_ i: Int, _ outcome: BackgroundItem.Outcome, at ts: Date) {
        items[i].endedAt = ts
        items[i].outcome = outcome
        touched = true
    }

    /// `<subagent_tokens>72306</subagent_tokens>` or `subagent_tokens: 72306`.
    static func number(_ key: String, in text: String) -> Int? {
        guard let range = text.range(of: key + #"(>|:\s*)\d+"#, options: .regularExpression) else { return nil }
        return Int(text[range].drop { !$0.isNumber })
    }

    private static func text(of block: [String: Any]) -> String {
        if let text = block["content"] as? String { return text }
        return (block["content"] as? [[String: Any]] ?? []).compactMap { $0["text"] as? String }.joined(separator: "\n")
    }
}

/// A PTY subagent's own transcript, `subagents/agent-<id>.jsonl` beside the session's. A running
/// foreground subagent's id is not in the main transcript yet; its `.meta.json` names the
/// `toolUseId` that started it.
public enum SubagentTranscript {
    /// An id read from a transcript becomes a file name: letters, digits, `_` and `-` only, so it
    /// cannot leave `subagents/`. Decided here, once.
    public static func isValidID(_ id: String) -> Bool {
        !id.isEmpty && id.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_" || $0 == "-") }
    }

    public static func path(in dir: String, agentID: String?, toolUseID: String) -> String? {
        let fm = FileManager.default
        if let agentID {
            guard isValidID(agentID) else { return nil }
            let path = dir + "/agent-\(agentID).jsonl"
            return fm.fileExists(atPath: path) ? path : nil
        }
        for name in (try? fm.contentsOfDirectory(atPath: dir)) ?? [] where name.hasSuffix(".meta.json") {
            guard let data = fm.contents(atPath: dir + "/" + name),
                  let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                  obj["toolUseId"] as? String == toolUseID else { continue }
            let path = dir + "/" + name.replacingOccurrences(of: ".meta.json", with: ".jsonl")
            return fm.fileExists(atPath: path) ? path : nil
        }
        return nil
    }
}
