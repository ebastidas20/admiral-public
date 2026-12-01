import Foundation

/// An ACP tab's background work, folded from claude-agent-acp's updates in arrival order
/// (`AcpUpdate.decode` puts a call's `.claudeTool` first). Only top-level work is a row: a
/// subagent's own calls — and subagents it starts — are its activity (`children`). `apply`
/// returns whether a row or its activity changed.
///
/// What ends a row: a foreground subagent's call completing or failing, a `TaskStop` naming
/// a row's task, and — from an agent speaking AIR (`asyncTasks`, `nativeSubagentSessions`) — the
/// agent's own word: `subagent_state_update` / `async_task_state_update`. Without AIR nothing else
/// does: the turn a finished background task wakes names no task (F4), so an async subagent, a
/// background command or a monitor stays "started … ago" until stopped, expired (a monitor),
/// dismissed, or the tab's session starts over (`SessionManager`).
///
/// In AIR mode a subagent is no `Agent` call: it is `subagent_spawned`, its row keyed by its
/// session id, and its own calls arrive on that session id (`applyChild`).
///
/// Bounded: a row is dropped `BackgroundWork.linger` after it ended (or when dismissed, or when a
/// monitor expires), with its activity; a call is forgotten once it ended unless a row or a
/// nested subagent still needs it, and only the input keys read here are kept (an Edit's file contents never are).
public struct AcpBackgroundTracker: Sendable {
    public private(set) var items: [BackgroundItem] = []
    /// Each subagent row's calls, oldest first, the last `childCap`.
    public private(set) var children: [String: [ActivityEntry]] = [:]
    static let childCap = 50
    /// More rows than this drop the oldest ended one, else the oldest: an agent's background rows
    /// never end by themselves, so only a cap keeps a long session's list bounded (a dismissed
    /// row is already gone).
    static let maxItems = 64

    /// What is known of each call still in play.
    private var calls: [String: Call] = [:]
    private struct Call: Sendable {
        var toolName: String?
        var parent: String?
        var title = ""
        var input: [String: JSONValue] = [:]
    }
    /// The `rawInput` keys this tracker reads; every other key is dropped on arrival.
    private static let inputKeys: Set<String> = [
        "description", "subagent_type", "run_in_background", "command", "task_id", "shell_id",
    ]
    /// The background tasks a subagent started (AIR `async_task_spawned` on its session): its
    /// activity, not rows. Task id → its row and its entry there, until the task ends or the row goes.
    private var childTasks: [String: ChildTask] = [:]
    private struct ChildTask: Sendable {
        var row: String
        var entry: String
    }
    /// Whether the current `apply` changed `items` or `children`.
    private var dirty = false

    /// How many calls are remembered (tests: it stays bounded).
    var callCount: Int { calls.count }
    /// The input keys remembered for call `id` (tests: only `inputKeys`).
    func rememberedInput(_ id: String) -> Set<String>? { calls[id].map { Set($0.input.keys) } }

    public init() {}

    public mutating func apply(_ update: AcpUpdate, now: Date = Date()) -> Bool {
        dirty = false
        dropEnded(now: now)
        switch update {
        case .claudeTool, .toolCall, .toolCallUpdate:
            call(update, under: nil, now: now)
        case let .terminalOutput(id, data):
            guard let i = index(id), items[i].kind == .command, case .none = items[i].activity,
                  let file = BackgroundWork.outputFile(in: data) else { break }
            edit(i) { $0.activity = .agentFile(file) }
        case let .subagentStarted(id, name, task):
            subagentStarted(id, name: name, task: task, now: now)
        case let .subagentState(id, state):
            guard let outcome = Self.outcome(state), let i = index(Self.subagentRow(id)),
                  items[i].endedAt == nil else { break }
            end(i, outcome, at: now)
        case let .asyncTaskStarted(id, name, taskType, toolCallID):
            guard !id.isEmpty, let kind = Self.taskKind(taskType) else { break }
            if let toolCallID, let root = root(of: toolCallID) {
                childTaskStarted(id, row: root, name: name, taskType: taskType, call: toolCallID, now: now)
            } else {
                taskStarted(id, kind: kind, name: name, call: toolCallID, now: now)
            }
        case let .asyncTaskState(id, state):
            taskEnded(id, state: state, now: now)
        default:
            break
        }
        return dirty
    }

    /// An update on a subagent's own session (AIR `nativeSubagentSessions`): its calls and the
    /// background tasks it starts are its row's activity, never rows. Ignored unless that
    /// subagent has a row. Returns whether a row or its activity changed.
    public mutating func applyChild(_ sessionID: String, _ update: AcpUpdate, now: Date = Date()) -> Bool {
        dirty = false
        dropEnded(now: now)
        if case let .asyncTaskState(id, state) = update {
            // Its row may already have ended; the task's entry is found by its id alone.
            taskEnded(id, state: state, now: now)
            return dirty
        }
        let row = Self.subagentRow(sessionID)
        guard !row.isEmpty, let i = index(row), items[i].kind == .subagent else { return dirty }
        switch update {
        case .claudeTool, .toolCall, .toolCallUpdate:
            call(update, under: row, now: now)
        case let .asyncTaskStarted(id, name, taskType, toolCallID):
            guard !id.isEmpty, Self.taskKind(taskType) != nil else { break }
            childTaskStarted(id, row: row, name: name, taskType: taskType, call: toolCallID, now: now)
        default:
            break
        }
        return dirty
    }

    /// Drops `id`'s row, its activity and its calls (the user dismissed it).
    public mutating func dismiss(_ id: String) {
        guard let i = index(id) else { return }
        remove(rows: [items[i].id])
    }

    /// A turn ended under its work (it finished or was cancelled): every running foreground row
    /// ends `stopped`, since its call can no longer complete. Background rows are left as they
    /// are — their end was never reported and is not inferred now (D8); they go when dismissed.
    /// Calls in flight are forgotten. Returns whether anything changed. Called by `SessionManager`
    /// at every turn end; a restart or an exit drops the whole tracker instead (`reset`).
    public mutating func abort(now: Date) -> Bool {
        dirty = false
        for i in items.indices where items[i].endedAt == nil && !items[i].background {
            end(i, .stopped, at: now)
        }
        let open = Set(items.filter { $0.endedAt == nil }.map(\.id))
        calls = calls.filter { id, _ in open.contains(id) || root(of: id).map(open.contains) == true }
        return dirty
    }

    // MARK: - Folding

    /// A tool call's update. `parent`: the subagent row it runs under, when it arrived on that
    /// subagent's session — it wins over `parentToolUseId`, which names an `Agent` call AIR never sends.
    private mutating func call(_ update: AcpUpdate, under parent: String?, now: Date) {
        switch update {
        case let .claudeTool(meta):
            var call = calls[meta.toolCallID] ?? Call()
            if let name = meta.toolName { call.toolName = name }
            if let parent = parent ?? meta.parentToolUseID { call.parent = parent }
            calls[meta.toolCallID] = call
            if let response = meta.response { respond(meta.toolCallID, response, now: now) }
        case let .toolCall(id, title, _, status, rawInput, _):
            var call = calls[id] ?? Call()
            call.title = title
            if let parent { call.parent = parent }
            Self.merge(rawInput, into: &call)
            calls[id] = call
            upsert(id, now: now)
            if let status { close(id, status: status, now: now) }
        case let .toolCallUpdate(id, status, _, _, rawInput, _):
            guard var call = calls[id] else { break }
            if let parent { call.parent = parent }
            Self.merge(rawInput, into: &call)
            calls[id] = call
            upsert(id, now: now)
            if let status { close(id, status: status, now: now) }
        default:
            break
        }
    }

    /// AIR `subagent_spawned`: a row keyed by the subagent's session id. A re-wake
    /// (`<id>:generation:N`, its task a `<task-notification>`) is the same row running again.
    private mutating func subagentStarted(_ session: String, name: String?, task: String?, now: Date) {
        let id = Self.subagentRow(session)
        guard !id.isEmpty else { return }
        let rewake = id != session
        let detail = rewake ? nil : task?.split(separator: "\n", maxSplits: 1).first.map(String.init)
        let i = row(id, orMake: {
            BackgroundItem(id: id, kind: .subagent, title: name ?? "Subagent", detail: detail, startedAt: now,
                           endReported: true, background: true, activity: .agentCalls)
        })
        edit(i) { item in
            item.endedAt = nil
            item.outcome = nil
        }
    }

    /// AIR `async_task_spawned` on the tab's own session: the row of the call that launched it
    /// (today's Bash / Monitor row, keyed by its tool_use id) — never a second one — else a new
    /// row keyed by the task id. Either way the agent will report its end.
    private mutating func taskStarted(_ task: String, kind: BackgroundItem.Kind, name: String?, call: String?,
                                      now: Date) {
        let id = call ?? task
        let i = row(id, orMake: {
            BackgroundItem(id: id, kind: kind, title: name ?? (kind == .monitor ? "Monitor" : "Background command"),
                           startedAt: now, endReported: true, background: true)
        })
        edit(i) { item in
            item.taskID = task
            item.endReported = true
            item.background = true
        }
    }

    /// AIR `async_task_state_update`: ends the row running task `task`, else the subagent's
    /// activity entry for it. A state that is no end (running, idle) changes nothing.
    private mutating func taskEnded(_ task: String, state: String, now: Date) {
        guard !task.isEmpty, let outcome = Self.outcome(state) else { return }
        if let i = items.firstIndex(where: { $0.taskID == task || $0.id == task }) {
            if items[i].endedAt == nil { end(i, outcome, at: now) }
            return
        }
        guard let owner = childTasks.removeValue(forKey: task), var list = children[owner.row],
              let j = list.firstIndex(where: { $0.id == owner.entry }),
              case let .tool(old) = list[j].kind else { return }
        var tool = old
        tool.status = outcome == .done ? .completed : .failed
        tool.endedTS = SessionManager.acpChatTimestamp(now)
        list[j].kind = .tool(tool)
        setChildren(owner.row, list)
    }

    /// A background task a subagent started: its launching call's entry (else a new one) runs
    /// until the task's end is reported, whatever the call itself returned.
    private mutating func childTaskStarted(_ task: String, row: String, name: String?, taskType: String, call: String?,
                                           now: Date) {
        guard let i = index(row) else { return }
        let entry = call ?? task
        childTasks[task] = ChildTask(row: row, entry: entry)
        var list = children[row] ?? []
        if let j = list.firstIndex(where: { $0.id == entry }) {
            guard case let .tool(old) = list[j].kind, old.status == .completed else { return }
            var tool = old
            tool.status = .running
            tool.endedTS = nil
            list[j].kind = .tool(tool)
        } else {
            let tool = taskType == "monitor" ? "Monitor" : "Bash"
            list.append(ActivityEntry(id: entry, ts: SessionManager.acpChatTimestamp(now), kind: .tool(ChatTool(
                id: entry, name: tool, title: name ?? tool))))
            edit(i) { $0.toolUses += 1 }
            if list.count > Self.childCap { list.removeFirst(list.count - Self.childCap) }
        }
        setChildren(row, list)
    }

    /// Creates or refreshes the row for a top-level call that is background work, or records a
    /// subagent's call as its activity.
    private mutating func upsert(_ id: String, now: Date) {
        guard let call = calls[id] else { return }
        if call.parent != nil {
            child(id, call, now: now)
            return
        }
        let description = call.input["description"]?.stringValue.flatMap { $0.isEmpty ? nil : $0 }
        let background = call.input["run_in_background"]?.boolValue == true
        switch call.toolName {
        case "Agent", "Task":
            let i = row(id, orMake: {
                BackgroundItem(id: id, kind: .subagent, title: "Subagent", startedAt: now, endReported: true,
                               background: false, activity: .agentCalls)
            })
            edit(i) { item in
                if let description { item.title = description }
                item.detail = call.input["subagent_type"]?.stringValue ?? item.detail
            }
            if background { markBackground(i) }
        case "Bash" where background || index(id) != nil:
            let command = call.input["command"]?.stringValue
            let i = row(id, orMake: {
                BackgroundItem(id: id, kind: .command, title: "Background command", startedAt: now,
                               endReported: false, background: true)
            })
            edit(i) { item in
                item.title = description ?? command ?? item.title
                item.detail = command ?? item.detail
            }
        case "Monitor":
            let i = row(id, orMake: {
                BackgroundItem(id: id, kind: .monitor, title: "Monitor", startedAt: now, endReported: false,
                               background: true)
            })
            edit(i) { item in
                if let description { item.title = description }
                item.detail = call.input["command"]?.stringValue ?? item.detail
            }
        default:
            break
        }
    }

    /// `toolResponse`: a heartbeat, an async launch, a background task id, a monitor's expiry.
    private mutating func respond(_ id: String, _ response: JSONValue, now: Date) {
        guard calls[id]?.parent == nil else { return }
        if case let .number(seconds)? = response["elapsedTimeSeconds"] {
            let start = now.addingTimeInterval(-seconds)
            upsert(id, now: start)
            if let i = index(id) { edit(i) { $0.startedAt = min($0.startedAt, start) } }
        }
        if response["status"]?.stringValue == "async_launched" || response["isAsync"]?.boolValue == true {
            upsert(id, now: now)
            if let i = index(id) {
                markBackground(i)
                edit(i) { item in
                    item.taskID = response["agentId"]?.stringValue ?? item.taskID
                    if let description = response["description"]?.stringValue, !description.isEmpty {
                        item.title = description
                    }
                }
            }
        }
        if let task = response["backgroundTaskId"]?.stringValue {
            calls[id]?.input["run_in_background"] = .bool(true)
            upsert(id, now: now)
            if let i = index(id) { edit(i) { $0.taskID = task } }
        }
        if let task = response["taskId"]?.stringValue, let i = index(id), items[i].kind == .monitor {
            edit(i) { item in
                item.taskID = task
                if case let .number(ms)? = response["timeoutMs"] {
                    item.expiresAt = BackgroundWork.monitorExpiry(
                        start: item.startedAt, timeoutMs: ms, persistent: response["persistent"]?.boolValue)
                }
            }
        }
    }

    /// A call reached a status. A foreground subagent ends with its call; a background launch
    /// ending says nothing about the work (unless the launch itself failed); a TaskStop ends
    /// the row whose task it names. Then the call is forgotten unless something still needs it.
    private mutating func close(_ id: String, status: String, now: Date) {
        guard status == "completed" || status == "failed" else { return }
        let call = calls[id]
        if call?.toolName == "TaskStop", status == "completed",
           let task = call?.input["task_id"]?.stringValue ?? call?.input["shell_id"]?.stringValue,
           let i = items.firstIndex(where: { $0.taskID == task && $0.endedAt == nil }) {
            end(i, .stopped, at: now)
        }
        if call?.parent != nil { finishChild(id, failed: status == "failed", now: now) }
        if let i = index(id), items[i].endedAt == nil {
            if !items[i].background { end(i, status == "failed" ? .failed : .done, at: now) }
            else if status == "failed" { end(i, .failed, at: now) }
        }
        forgetIfDone(id)
    }

    /// An ended call's entry goes unless it is a row (kept until the row is pruned) or a nested
    /// subagent, which `root(of:)` walks through for its own calls (kept until its root goes).
    private mutating func forgetIfDone(_ id: String) {
        guard index(id) == nil, let call = calls[id] else { return }
        let subagent = call.toolName == "Agent" || call.toolName == "Task"
        if subagent, root(of: id) != nil { return }
        calls[id] = nil
    }

    /// A subagent's call: into its root row's activity.
    private mutating func child(_ id: String, _ call: Call, now: Date) {
        guard let root = root(of: id), let i = index(root) else { return }
        var list = children[root] ?? []
        if let j = list.firstIndex(where: { $0.id == id }) {
            if case let .tool(old) = list[j].kind {
                var tool = old
                tool.title = call.title.isEmpty ? old.title : call.title
                list[j].kind = .tool(tool)
            }
        } else {
            let name = call.toolName ?? "tool"
            list.append(ActivityEntry(id: id, ts: SessionManager.acpChatTimestamp(now), kind: .tool(ChatTool(
                id: id, name: name, title: call.title.isEmpty ? name : call.title))))
            edit(i) { $0.toolUses += 1 }
            if list.count > Self.childCap { list.removeFirst(list.count - Self.childCap) }
        }
        setChildren(root, list)
        edit(i) { item in
            item.lastActivity = call.title.isEmpty ? item.lastActivity : call.title
            item.lastActivityAt = now
        }
    }

    private mutating func finishChild(_ id: String, failed: Bool, now: Date) {
        // The call that sent a task to the background returning is not the task ending.
        if !failed, childTasks.values.contains(where: { $0.entry == id }) { return }
        guard let root = root(of: id), var list = children[root],
              let j = list.firstIndex(where: { $0.id == id }), case let .tool(old) = list[j].kind else { return }
        var tool = old
        tool.status = failed ? .failed : .completed
        tool.endedTS = SessionManager.acpChatTimestamp(now)
        list[j].kind = .tool(tool)
        setChildren(root, list)
    }

    /// The top-level row a call runs under, through nested subagents (at most 8 deep).
    private func root(of id: String) -> String? {
        var current = calls[id]?.parent
        for _ in 0..<8 {
            guard let parent = current else { return nil }
            if index(parent) != nil { return parent }
            current = calls[parent]?.parent
        }
        return nil
    }

    private mutating func markBackground(_ i: Int) {
        edit(i) { item in
            item.background = true
            item.endReported = false
            // An async launch's call can complete before its `async_launched` response arrives; the
            // completion was taken for a foreground subagent's end, so the later evidence undoes
            // it — the launch completing never ends background work (D8).
            if item.outcome == .done {
                item.endedAt = nil
                item.outcome = nil
            }
        }
    }

    private mutating func end(_ i: Int, _ outcome: BackgroundItem.Outcome, at date: Date) {
        edit(i) { item in
            item.endedAt = date
            item.outcome = outcome
        }
    }

    // MARK: - Storage

    /// The tick's prune: rows that ended `linger` or more ago, and monitors past their expiry, go
    /// (`apply` does the same on each update, but a quiet agent sends none). Returns whether any went.
    @discardableResult
    public mutating func prune(now: Date) -> Bool {
        dirty = false
        dropEnded(now: now)
        return dirty
    }

    /// Rows that ended `linger` or more ago, and monitors past their expiry, go, with their
    /// activity and calls.
    private mutating func dropEnded(now: Date) {
        let gone = items.filter { item in
            if let ended = item.endedAt { return now.timeIntervalSince(ended) >= BackgroundWork.linger }
            return item.expiresAt.map { now >= $0 } ?? false
        }.map(\.id)
        if !gone.isEmpty { remove(rows: Set(gone)) }
    }

    private mutating func remove(rows ids: Set<String>) {
        let owned = Set(calls.keys.filter { ids.contains($0) || root(of: $0).map(ids.contains) == true })
        items.removeAll { ids.contains($0.id) }
        for id in ids { children[id] = nil }
        childTasks = childTasks.filter { !ids.contains($0.value.row) }
        calls = calls.filter { !owned.contains($0.key) }
        dirty = true
    }

    /// Mutates row `i`, marking the apply dirty only when the row really changed.
    private mutating func edit(_ i: Int, _ body: (inout BackgroundItem) -> Void) {
        let old = items[i]
        body(&items[i])
        if items[i] != old { dirty = true }
    }

    private mutating func setChildren(_ root: String, _ list: [ActivityEntry]) {
        guard children[root] != list else { return }
        children[root] = list
        dirty = true
    }

    private func index(_ id: String) -> Int? { items.firstIndex { $0.id == id } }

    /// The row for `id`, made by `make` when there is none yet.
    private mutating func row(_ id: String, orMake make: () -> BackgroundItem) -> Int {
        if let i = index(id) { return i }
        var item = make()
        item.dismissable = true   // see `BackgroundItem.dismissable`
        items.append(item)
        dirty = true
        if items.count > Self.maxItems {
            remove(rows: [(items.first { $0.endedAt != nil } ?? items[0]).id])
        }
        return items.count - 1
    }

    /// A subagent's row id: its session id without a re-wake's `:generation:N`.
    static func subagentRow(_ session: String) -> String {
        session.range(of: ":generation:").map { String(session[..<$0.lowerBound]) } ?? session
    }

    /// An AIR task or subagent state that ends it; nil for one that does not (running, idle).
    static func outcome(_ state: String) -> BackgroundItem.Outcome? {
        switch state {
        case "completed": .done
        case "failed": .failed
        case "cancelled", "stopped", "killed": .stopped
        default: nil
        }
    }

    /// The row kind of an AIR task; nil for one that is no row (`turn`: "Claude is working").
    static func taskKind(_ taskType: String) -> BackgroundItem.Kind? {
        switch taskType {
        case "shell": .command
        case "monitor": .monitor
        default: nil
        }
    }

    /// Keeps only `inputKeys` of a call's input.
    private static func merge(_ rawInput: JSONValue?, into call: inout Call) {
        guard case let .object(fields)? = rawInput else { return }
        for (key, value) in fields where inputKeys.contains(key) { call.input[key] = value }
    }
}
