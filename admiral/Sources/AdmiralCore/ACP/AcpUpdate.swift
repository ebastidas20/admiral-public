import Foundation

public struct AcpPlanEntry: Sendable, Equatable {
    public var content: String
    public var status: String
    public var priority: String?

    public init(content: String, status: String, priority: String?) {
        self.content = content
        self.status = status
        self.priority = priority
    }
}

/// One item of a tool call's `content` (ACP §tool-calls): text, a file diff (`oldText` nil = a
/// new file), or a terminal the agent streams through `_meta.terminal_output`.
public enum AcpToolContent: Hashable, Sendable {
    case text(String)
    case diff(path: String, oldText: String?, newText: String)
    case terminal(id: String)
}

/// What claude-agent-acp says about a tool call on `_meta.claudeCode`: the Claude tool's name
/// (`Agent`, `Bash`, `Monitor`, `TaskStop`, …), the subagent call it runs under
/// (`parentToolUseId`), and the tool's own response when it has one (`toolResponse`: a foreground
/// subagent's `elapsedTimeSeconds` heartbeat, an async launch's `agentId`, a background command's
/// `backgroundTaskId`, a monitor's `taskId` and `timeoutMs`).
public struct AcpClaudeToolMeta: Sendable, Equatable {
    public var toolCallID: String
    public var toolName: String?
    public var parentToolUseID: String?
    public var response: JSONValue?

    public init(toolCallID: String, toolName: String?, parentToolUseID: String?, response: JSONValue?) {
        self.toolCallID = toolCallID
        self.toolName = toolName
        self.parentToolUseID = parentToolUseID
        self.response = response
    }
}

/// A decoded `session/update` notification. Decoding is tolerant: missing fields take defaults.
public enum AcpUpdate: Sendable, Equatable {
    case agentMessage(String)
    case agentThought(String)
    case userMessage(String)
    case toolCall(
        id: String, title: String, kind: String?, status: String?, rawInput: JSONValue?, locations: [String])
    /// `rawInput`: the call's input when this update carries it — claude-agent-acp opens every
    /// call with `{}` and sends the real input on its first update.
    /// `content`: the text items joined (nil when none); `items`: every content item, in order.
    case toolCallUpdate(
        id: String, status: String?, content: String?, locations: [String], rawInput: JSONValue? = nil,
        items: [AcpToolContent] = [])
    /// A command's output, streamed on a tool call's `_meta.terminal_output` (the terminal id is
    /// the tool call id) — claude-agent-acp's channel for a client advertising
    /// `clientCapabilities._meta.terminal_output`.
    case terminalOutput(toolCallID: String, data: String)
    /// The command ended (`_meta.terminal_exit`); `exitCode` nil when it was signalled.
    case terminalExit(toolCallID: String, exitCode: Int?)
    /// The call's `_meta.claudeCode` (`AcpClaudeToolMeta`). Decoded first among a notification's updates.
    case claudeTool(AcpClaudeToolMeta)
    case plan([AcpPlanEntry])
    case availableCommands([AcpCommandInfo])
    case currentMode(String)
    /// `config_option_update`: the agent's FULL option list.
    case configOptions([AcpConfigOption])
    /// `compaction_update`: `status` in_progress | completed | failed | cancelled; `error` why it failed.
    case compaction(status: String?, error: String?)
    /// A `usage_update` carrying `cost`: the agent finished one model query. It is the only end
    /// marker of a turn the agent started itself (a background task finished), which has no
    /// prompt in flight and so no `stopReason`.
    case queryFinished
    /// A `usage_update`: the tab's context now (`used` drops after a compaction) and, when the
    /// agent passed on a rate-limit event, its account's weekly window. Decoded from every
    /// `usage_update`, before `.queryFinished` when that one carries `cost`.
    case usage(context: ContextUsage, weekly: WeeklyUsage?)
    /// An `agent_message_chunk` marked `_meta.claudeCode.kind: "informational"`: the harness
    /// speaking, not the agent. claude-agent-acp sends a hook's `systemMessage` this way
    /// ("**Notice:** PreToolUse:Bash says: …", level `notice`). `text` has the bold label dropped.
    case informational(text: String, level: String?)
    /// AIR `subagent_spawned` (needs `nativeSubagentSessions` at initialize).
    case subagentStarted(id: String, name: String?, task: String?)
    /// AIR `subagent_state_update`: `state` is e.g. `completed`.
    case subagentState(id: String, state: String)
    /// AIR `async_task_spawned` (needs `asyncTasks`): a background command; `taskType` e.g. `shell`.
    case asyncTaskStarted(id: String, name: String?, taskType: String, toolCallID: String?)
    /// AIR `async_task_state_update`.
    case asyncTaskState(id: String, state: String)
    case unknown(String)

    /// The notification's updates: what claude-agent-acp says about the call first (`.claudeTool`),
    /// then the primary one, then what rode on its `_meta` (terminal output, terminal exit). An
    /// update that closes its call (`completed` / `failed`) comes after its output instead, so no
    /// consumer ever sees output for a call it has already closed.
    public static func decode(_ params: JSONValue) -> (sessionID: String, updates: [AcpUpdate])? {
        guard let sid = params["sessionId"]?.stringValue, let u = params["update"] else { return nil }
        let primary = decodeUpdate(u)
        let about = claudeTool(u).map { [$0] } ?? []
        // A usage_update is its reading, then (with `cost`) the query's end — never `.unknown`.
        let usage = usageUpdate(u).map { [$0] } ?? []
        let main: [AcpUpdate] = usage.isEmpty ? [primary]
            : (primary == .queryFinished ? usage + [primary] : usage)
        let extras = metaUpdates(u["_meta"])
        guard !extras.isEmpty else { return (sid, about + main) }
        let closes = ["completed", "failed"].contains(u["status"]?.stringValue ?? "")
        return (sid, about + (closes ? extras + main : main + extras))
    }

    private static func claudeTool(_ u: JSONValue) -> AcpUpdate? {
        guard let id = u["toolCallId"]?.stringValue, let meta = u["_meta"]?["claudeCode"] else { return nil }
        let name = meta["toolName"]?.stringValue
        let parent = meta["parentToolUseId"]?.stringValue
        let response = meta["toolResponse"]
        guard name != nil || parent != nil || response != nil else { return nil }
        return .claudeTool(AcpClaudeToolMeta(toolCallID: id, toolName: name, parentToolUseID: parent,
                                             response: response))
    }

    private static func usageUpdate(_ u: JSONValue) -> AcpUpdate? {
        guard u["sessionUpdate"]?.stringValue == "usage_update",
              case let .number(used)? = u["used"], case let .number(size)? = u["size"],
              let used = JSONValue.safeInt(used), let size = JSONValue.safeInt(size) else { return nil }
        let meta = u["_meta"]
        return .usage(
            context: ContextUsage(
                used: used, size: size, model: meta?["_claude/model"]?.stringValue),
            weekly: AcpRateLimit.weekly(meta?["_claude/rateLimit"]))
    }

    private static func metaUpdates(_ meta: JSONValue?) -> [AcpUpdate] {
        guard let meta else { return [] }
        var out: [AcpUpdate] = []
        if let output = meta["terminal_output"], let id = output["terminal_id"]?.stringValue,
           let data = output["data"]?.stringValue, !data.isEmpty {
            out.append(.terminalOutput(toolCallID: id, data: data))
        }
        if let exit = meta["terminal_exit"], let id = exit["terminal_id"]?.stringValue {
            var code: Int?
            if case let .number(n)? = exit["exit_code"] { code = Int(n) }
            out.append(.terminalExit(toolCallID: id, exitCode: code))
        }
        return out
    }

    private static func toolContent(_ item: JSONValue) -> AcpToolContent? {
        switch item["type"]?.stringValue {
        case "diff":
            guard let path = item["path"]?.stringValue else { return nil }
            return .diff(path: path, oldText: item["oldText"]?.stringValue,
                         newText: item["newText"]?.stringValue ?? "")
        case "terminal":
            return item["terminalId"]?.stringValue.map(AcpToolContent.terminal(id:))
        default:
            let t = item["content"]?.asText ?? ""
            return t.isEmpty ? nil : .text(t)
        }
    }

    private static func decodeUpdate(_ u: JSONValue) -> AcpUpdate {
        let kind = u["sessionUpdate"]?.stringValue ?? ""
        let text = u["content"]?.asText ?? ""
        let locations = (u["locations"]?.arrayValue ?? []).compactMap { $0["path"]?.stringValue }
        switch kind {
        case "agent_message_chunk":
            let meta = u["_meta"]?["claudeCode"]
            guard meta?["kind"]?.stringValue == "informational" else { return .agentMessage(text) }
            let unlabelled = text.replacingOccurrences(
                of: #"^\*\*[A-Za-z ]+:\*\*\s*"#, with: "", options: .regularExpression)
            return .informational(text: unlabelled, level: meta?["level"]?.stringValue)
        case "agent_thought_chunk": return .agentThought(text)
        case "user_message_chunk": return .userMessage(text)
        case "tool_call":
            return .toolCall(
                id: u["toolCallId"]?.stringValue ?? "",
                title: u["title"]?.stringValue ?? "",
                kind: u["kind"]?.stringValue,
                status: u["status"]?.stringValue,
                rawInput: u["rawInput"],
                locations: locations)
        case "tool_call_update":
            // Items are `{type:"content",content:{type:"text",text}}` or `{type:"diff"|"terminal",…}`.
            let items = (u["content"]?.arrayValue ?? []).compactMap(toolContent)
            let parts = items.compactMap { item -> String? in
                if case let .text(t) = item { return t }
                return nil
            }
            return .toolCallUpdate(
                id: u["toolCallId"]?.stringValue ?? "",
                status: u["status"]?.stringValue,
                content: parts.isEmpty ? nil : parts.joined(separator: "\n"),
                locations: locations,
                rawInput: u["rawInput"],
                items: items)
        case "plan":
            return .plan((u["entries"]?.arrayValue ?? []).map {
                AcpPlanEntry(
                    content: $0["content"]?.stringValue ?? "",
                    status: $0["status"]?.stringValue ?? "pending",
                    priority: $0["priority"]?.stringValue)
            })
        case "available_commands_update":
            return .availableCommands((u["availableCommands"]?.arrayValue ?? []).compactMap {
                guard let name = $0["name"]?.stringValue else { return nil }
                return AcpCommandInfo(
                    name: name.hasPrefix("/") ? String(name.dropFirst()) : name,
                    description: $0["description"]?.stringValue ?? "",
                    hint: $0["input"]?["hint"]?.stringValue)
            })
        case "current_mode_update": return .currentMode(u["currentModeId"]?.stringValue ?? "")
        case "config_option_update": return .configOptions(AcpConfigOption.decodeAll(u))
        case "compaction_update":
            return .compaction(status: u["status"]?.stringValue, error: u["error"]?.stringValue)
        case "usage_update" where u["cost"] != nil: return .queryFinished
        case "subagent_spawned":
            return .subagentStarted(
                id: u["subagentSessionId"]?.stringValue ?? "",
                name: u["name"]?.stringValue,
                task: u["task"]?.stringValue)
        case "subagent_state_update":
            return .subagentState(
                id: u["subagentSessionId"]?.stringValue ?? "", state: u["state"]?.stringValue ?? "")
        case "async_task_spawned":
            return .asyncTaskStarted(
                id: u["asyncTaskId"]?.stringValue ?? "",
                name: u["name"]?.stringValue,
                taskType: u["taskType"]?.stringValue ?? "",
                toolCallID: u["toolCallId"]?.stringValue)
        case "async_task_state_update":
            return .asyncTaskState(
                id: u["asyncTaskId"]?.stringValue ?? "", state: u["state"]?.stringValue ?? "")
        default: return .unknown(kind)
        }
    }
}
