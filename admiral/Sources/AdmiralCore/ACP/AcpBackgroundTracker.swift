import Foundation

/// An ACP tab's background work, folded from claude-agent-acp's updates in arrival order
/// (`AcpUpdate.decode` puts a call's `.claudeTool` first). Only top-level work is a row: a
/// subagent's own calls — and subagents it starts — are its activity (`children`). `apply`
/// returns whether a row changed.
///
/// What ends a row: a foreground subagent's call completing or failing, and a `TaskStop` naming
/// a row's task. Nothing else: the turn a finished background task wakes names no task (F4), so
/// an async subagent, a background command or a monitor stays "started … ago" until stopped,
/// expired (a monitor), dismissed, or the tab's session starts over (`SessionManager`).
public struct AcpBackgroundTracker: Sendable {
    public private(set) var items: [BackgroundItem] = []
    /// Each subagent row's calls, oldest first, the last `childCap`.
    public private(set) var children: [String: [ActivityEntry]] = [:]
    static let childCap = 50

    /// What is known of each call seen, background work or not.
    private var calls: [String: Call] = [:]
    private struct Call: Sendable {
        var toolName: String?
        var parent: String?
        var title = ""
        var input: [String: JSONValue] = [:]
    }

    public init() {}

    public mutating func apply(_ update: AcpUpdate, now: Date = Date()) -> Bool {
        let before = items
        switch update {
        case let .claudeTool(meta):
            var call = calls[meta.toolCallID] ?? Call()
            if let name = meta.toolName { call.toolName = name }
            if let parent = meta.parentToolUseID { call.parent = parent }
            calls[meta.toolCallID] = call
            if let response = meta.response { respond(meta.toolCallID, response, now: now) }
        case let .toolCall(id, title, _, status, rawInput, _):
            var call = calls[id] ?? Call()
            call.title = title
            Self.merge(rawInput, into: &call)
            calls[id] = call
            upsert(id, now: now)
            if let status { close(id, status: status, now: now) }
        case let .toolCallUpdate(id, status, _, _, rawInput, _):
            guard var call = calls[id] else { break }
            Self.merge(rawInput, into: &call)
            calls[id] = call
            upsert(id, now: now)
            if let status { close(id, status: status, now: now) }
        case let .terminalOutput(id, data):
            guard let i = index(id), items[i].kind == .command, case .none = items[i].activity,
                  let file = BackgroundWork.outputFile(in: data) else { break }
            items[i].activity = .agentFile(file)
        default:
            break
        }
        return items != before
    }

    // MARK: - Folding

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
            if let description { items[i].title = description }
            items[i].detail = call.input["subagent_type"]?.stringValue ?? items[i].detail
            if background { markBackground(i) }
        case "Bash" where background || index(id) != nil:
            let command = call.input["command"]?.stringValue
            let i = row(id, orMake: {
                BackgroundItem(id: id, kind: .command, title: "Background command", startedAt: now,
                               endReported: false, background: true)
            })
            items[i].title = description ?? command ?? items[i].title
            items[i].detail = command ?? items[i].detail
        case "Monitor":
            let i = row(id, orMake: {
                BackgroundItem(id: id, kind: .monitor, title: "Monitor", startedAt: now, endReported: false,
                               background: true)
            })
            if let description { items[i].title = description }
            items[i].detail = call.input["command"]?.stringValue ?? items[i].detail
        default:
            break
        }
    }

    /// `toolResponse`: a heartbeat, an async launch, a background task id, a monitor's expiry.
    private mutating func respond(_ id: String, _ response: JSONValue, now: Date) {
        guard calls[id]?.parent == nil else { return }
        if case let .number(seconds)? = response["elapsedTimeSeconds"] {
            upsert(id, now: now.addingTimeInterval(-seconds))
            if let i = index(id) { items[i].startedAt = min(items[i].startedAt, now.addingTimeInterval(-seconds)) }
        }
        if response["status"]?.stringValue == "async_launched" || response["isAsync"]?.boolValue == true {
            upsert(id, now: now)
            if let i = index(id) {
                markBackground(i)
                items[i].taskID = response["agentId"]?.stringValue ?? items[i].taskID
                if let description = response["description"]?.stringValue, !description.isEmpty {
                    items[i].title = description
                }
            }
        }
        if let task = response["backgroundTaskId"]?.stringValue {
            calls[id]?.input["run_in_background"] = .bool(true)
            upsert(id, now: now)
            if let i = index(id) { items[i].taskID = task }
        }
        if let task = response["taskId"]?.stringValue, let i = index(id), items[i].kind == .monitor {
            items[i].taskID = task
            if case let .number(ms)? = response["timeoutMs"] {
                items[i].expiresAt = items[i].startedAt.addingTimeInterval(ms / 1000)
            }
        }
    }

    /// A call reached a status. A foreground subagent ends with its call; a background launch
    /// ending says nothing about the work (unless the launch itself failed); a TaskStop ends
    /// the row whose task it names.
    private mutating func close(_ id: String, status: String, now: Date) {
        guard status == "completed" || status == "failed" else { return }
        let call = calls[id]
        if call?.toolName == "TaskStop", status == "completed",
           let task = call?.input["task_id"]?.stringValue ?? call?.input["shell_id"]?.stringValue,
           let i = items.firstIndex(where: { $0.taskID == task && $0.endedAt == nil }) {
            end(i, .stopped, at: now)
        }
        if call?.parent != nil { finishChild(id, failed: status == "failed", now: now) }
        guard let i = index(id), items[i].endedAt == nil else { return }
        if !items[i].background { end(i, status == "failed" ? .failed : .done, at: now) }
        else if status == "failed" { end(i, .failed, at: now) }
    }

    /// A subagent's call: into its root row's activity.
    private mutating func child(_ id: String, _ call: Call, now: Date) {
        guard let root = root(of: id), let i = index(root) else { return }
        let entry = ActivityEntry(id: id, ts: SessionManager.acpChatTimestamp(now), kind: .tool(ChatTool(
            id: id, name: call.toolName ?? "tool", title: call.title.isEmpty ? (call.toolName ?? "tool") : call.title)))
        var list = children[root] ?? []
        if let j = list.firstIndex(where: { $0.id == id }) {
            if case let .tool(old) = list[j].kind {
                var tool = old
                tool.title = call.title.isEmpty ? old.title : call.title
                list[j].kind = .tool(tool)
            }
        } else {
            list.append(entry)
            items[i].toolUses += 1
            if list.count > Self.childCap { list.removeFirst(list.count - Self.childCap) }
        }
        children[root] = list
        items[i].lastActivity = call.title.isEmpty ? items[i].lastActivity : call.title
        items[i].lastActivityAt = now
    }

    private mutating func finishChild(_ id: String, failed: Bool, now: Date) {
        guard let root = root(of: id), var list = children[root],
              let j = list.firstIndex(where: { $0.id == id }), case let .tool(old) = list[j].kind else { return }
        var tool = old
        tool.status = failed ? .failed : .completed
        tool.endedTS = SessionManager.acpChatTimestamp(now)
        list[j].kind = .tool(tool)
        children[root] = list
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
        items[i].background = true
        items[i].endReported = false
    }

    private mutating func end(_ i: Int, _ outcome: BackgroundItem.Outcome, at date: Date) {
        items[i].endedAt = date
        items[i].outcome = outcome
    }

    private func index(_ id: String) -> Int? { items.firstIndex { $0.id == id } }

    /// The row for `id`, made by `make` when there is none yet.
    private mutating func row(_ id: String, orMake make: () -> BackgroundItem) -> Int {
        if let i = index(id) { return i }
        items.append(make())
        return items.count - 1
    }

    private static func merge(_ rawInput: JSONValue?, into call: inout Call) {
        guard case let .object(fields)? = rawInput else { return }
        call.input.merge(fields) { _, new in new }
    }
}
