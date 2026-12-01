import XCTest
@testable import AdmiralCore

/// Records what each hook sees: the tool call ids of `onToolCall` and `onChildToolCall`, and
/// how many prompts and turn ends went through.
private final class ToolCallHooks: AcpTurnHooks, @unchecked Sendable {
    private let lock = NSLock()
    private var _ids: [String] = []
    private var _childIDs: [String] = []
    private var _prompts = 0
    private var _stops = 0
    var ids: [String] { lock.withLock { _ids } }
    var childIDs: [String] { lock.withLock { _childIDs } }
    var prompts: Int { lock.withLock { _prompts } }
    var stops: Int { lock.withLock { _stops } }

    func beforePrompt(_ text: String) async -> String {
        lock.withLock { _prompts += 1 }
        return text
    }
    func afterTurn(lastAssistantMessage: String) async -> String? {
        lock.withLock { _stops += 1 }
        return nil
    }
    func onToolCall(_ update: AcpUpdate) async {
        if let id = Self.id(update) { lock.withLock { _ids.append(id) } }
    }
    func onChildToolCall(_ session: String, _ update: AcpUpdate) async {
        if let id = Self.id(update) { lock.withLock { _childIDs.append(id) } }
    }
    func onCompaction() async {}

    private static func id(_ update: AcpUpdate) -> String? {
        switch update {
        case let .toolCall(id, _, _, _, _, _), let .toolCallUpdate(id, _, _, _, _, _): id
        default: nil
        }
    }
}

/// Real claude-agent-acp sessions (`AcpProbeLogs`) replayed through `AcpUpdate.decode`, the
/// controller's routing, and the tab's `AcpBackgroundTracker`, each update at its log time.
@MainActor
final class AcpBackgroundLifecycleTests: XCTestCase {
    private var dir: URL!

    override func setUp() async throws {
        try await super.setUp()
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("acp-life-\(UUID().uuidString)")
    }

    override func tearDown() { try? FileManager.default.removeItem(at: dir) }

    /// What the controller handed on, at the log time it arrived.
    private enum Routed {
        case own(AcpUpdate)
        case child(String, [AcpUpdate])
        case status(SessionStatus)
    }

    private struct Step {
        var t: Double
        var routed: Routed
    }

    private struct Replay {
        var steps: [Step]
        var mirror: String
        var hookIDs: [String]
        var childHookIDs: [String]
        var prompts: Int
        var stops: Int
    }

    private static func date(_ t: Double) -> Date { Date(timeIntervalSince1970: 1_000_000 + t) }

    /// Bounded polling: yields to the main actor until `condition` holds or 2 s pass.
    private func until(_ what: String, _ condition: () -> Bool) async {
        let deadline = Date().addingTimeInterval(2)
        while !condition() {
            if Date() > deadline { return XCTFail("timed out waiting for \(what)") }
            try? await Task.sleep(nanoseconds: 1_000_000)
        }
    }

    /// Feeds `log` to a controller with one prompt in flight, line by line: a `session/update`
    /// as the agent sent it, a `stopReason` result as the prompt's end.
    private func replay(_ log: String, session: String) async -> Replay {
        var steps: [Step] = []
        var now = 0.0
        let agent = ScriptedAgent()
        agent.on("session/new") { _ in .result(.object(["sessionId": .string(session)])) }
        let hooks = ToolCallHooks()
        let mirrorURL = TranscriptMirror.url(base: dir, session: "adm")
        var mirror: TranscriptMirror? = TranscriptMirror(url: mirrorURL, sessionID: "adm", cwd: "/workspace")
        let events = AcpSessionController.Events(
            status: { steps.append(Step(t: now, routed: .status($0))) },
            update: { update, _ in steps.append(Step(t: now, routed: .own(update))) },
            onChildUpdate: { sid, updates in steps.append(Step(t: now, routed: .child(sid, updates))) })
        let controller = AcpSessionController(
            config: AcpAgentConfig(name: "Probe", launch: AcpCommand(command: "npx"), cwd: "/workspace"),
            connection: JSONRPCConnection(transport: agent, log: { _ in }), mirror: mirror!,
            mcpServer: nil, hooks: hooks, events: events)
        mirror = nil
        await controller.start(.new)
        XCTAssertTrue(controller.accept("go"))
        await until("the prompt is in flight") { agent.heldPrompts == 1 }

        for line in log.split(separator: "\n") {
            guard let space = line.firstIndex(of: " "), let t = Double(line[..<space]) else { continue }
            now = t
            let message = ScriptedAgent.json(String(line[line.index(after: space)...]))
            let before = steps.count
            if let reason = message["result"]?["stopReason"]?.stringValue {
                agent.endPrompt(reason)
                await until("the turn ends at \(t)") {
                    steps[before...].contains { if case .status(.idle) = $0.routed { true } else { false } }
                }
            } else if let params = message["params"], let sid = params["sessionId"]?.stringValue,
                      let update = params["update"] {
                agent.notify(update: update, session: sid)
                await until("the update at \(t) is handed on") { steps.count > before }
            }
        }
        // Each hook call runs in its own Task: let them land before reading.
        await until("the hooks saw the calls") { hooks.ids.count + hooks.childIDs.count >= toolUpdates(steps) }
        controller.terminate()
        let text = (try? String(contentsOf: mirrorURL, encoding: .utf8)) ?? ""
        return Replay(steps: steps, mirror: text, hookIDs: hooks.ids, childHookIDs: hooks.childIDs,
                      prompts: hooks.prompts, stops: hooks.stops)
    }

    /// How many tool call updates the controller handed on, the tab's and its subagents'.
    private func toolUpdates(_ steps: [Step]) -> Int {
        steps.reduce(0) { n, step in
            switch step.routed {
            case let .own(update): n + (Self.isToolCall(update) ? 1 : 0)
            case let .child(_, updates): n + updates.filter(Self.isToolCall).count
            case .status: n
            }
        }
    }

    private static func isToolCall(_ update: AcpUpdate) -> Bool {
        switch update {
        case .toolCall, .toolCallUpdate: true
        default: false
        }
    }

    private struct Snapshot {
        var items: [BackgroundItem]
        var children: [String: [ActivityEntry]]

        func item(_ id: String) -> BackgroundItem? { items.first { $0.id == id } }
        func childIDs(_ id: String) -> [String] { (children[id] ?? []).map(\.id) }
        func childStatus(_ row: String, _ id: String) -> ChatTool.Status? {
            guard case let .tool(tool)? = children[row]?.first(where: { $0.id == id })?.kind else { return nil }
            return tool.status
        }
    }

    /// The steps into a tracker as `SessionManager` feeds it (a turn that ends — any status but
    /// busy — aborts), snapshotting it at each of `times` after the tick's prune. `titles`: every
    /// row title the tracker ever held.
    private func fold(_ steps: [Step], at times: [Double]) -> (snapshots: [Double: Snapshot], titles: Set<String>) {
        var tracker = AcpBackgroundTracker()
        var snapshots: [Double: Snapshot] = [:]
        var titles: Set<String> = []
        var pending = times.sorted()
        func snap(_ t: Double) {
            var copy = tracker
            copy.prune(now: Self.date(t))
            snapshots[t] = Snapshot(items: copy.items, children: copy.children)
        }
        for step in steps {
            while let next = pending.first, next < step.t {
                snap(next)
                pending.removeFirst()
            }
            let now = Self.date(step.t)
            switch step.routed {
            case let .own(update): _ = tracker.apply(update, now: now)
            case let .child(sid, updates): for update in updates { _ = tracker.applyChild(sid, update, now: now) }
            case let .status(status): if status != .busy { _ = tracker.abort(now: now) }
            }
            titles.formUnion(tracker.items.map(\.title))
        }
        pending.forEach(snap)
        return (snapshots, titles)
    }

    /// One row as a line: id, kind, title, detail, end (seconds into the log), task, calls.
    private static func describe(_ item: BackgroundItem, _ snap: Snapshot) -> String {
        let end = item.endedAt.map { String(format: "%.2f", $0.timeIntervalSince1970 - 1_000_000) } ?? "-"
        return [item.id, item.kind.rawValue, item.title, item.detail ?? "-", end, item.outcome?.rawValue ?? "-",
                "bg=\(item.background)", "reported=\(item.endReported)", item.taskID ?? "-",
                snap.childIDs(item.id).joined(separator: ",")].joined(separator: " | ")
    }

    // MARK: - Without AIR: today's rows

    /// An agent that never sends the lifecycle updates gets exactly the rows it got before them
    /// (captured from the tracker as it was before Task 5).
    func testAPlainSessionGivesTodaysRows() async {
        let replay = await replay(AcpProbeLogs.plain, session: "7ac0aa7b-83be-4a4a-b8b2-7d08aeb926b7")
        let (snaps, _) = fold(replay.steps, at: [8, 12, 50])
        let asyncAgent = "toolu_01QDLtD4t7frCKxBAi4RPGtp | subagent | Background sleep then PONG | general-purpose"
            + " | - | - | bg=true | reported=false | a220e39c65dbf48bb"
            + " | toolu_01FNJkS3RxpMiN44PBXHYuhz,toolu_01LfFXC8kmWCQwiQrNCadZFp"
        let command = "toolu_0159RLfpg3aR7JFYg83bnBHq | command | Sleep 40s then print bg-done"
            + " | sleep 40; echo bg-done | - | - | bg=true | reported=false | bksoli6cl | "
        let foreground = "toolu_01WS33GAABrpH44WkiTP4c2j | subagent | Foreground reply PING | general-purpose"
            + " | 5.82 | done | bg=false | reported=true | - | "
        for t in [8.0, 12] {
            XCTAssertEqual(snaps[t]!.items.map { Self.describe($0, snaps[t]!) }, [asyncAgent, command, foreground],
                           "at \(t) s")
        }
        XCTAssertEqual(snaps[50]!.items.map { Self.describe($0, snaps[50]!) }, [asyncAgent, command],
                       "background work never ends without AIR; the foreground row lingered and went")
        XCTAssertFalse(replay.steps.contains { if case .child = $0.routed { true } else { false } },
                       "no update on another session id")
    }

    // MARK: - With AIR

    private static let airSession = "f20b4fd5-e2b9-42c1-ac53-2f8a4852cdaf"
    private static let airCommand = "toolu_019RJTKVLXCiDTNehGi9uSiK"
    private static let airBackgroundAgent = "a1a299b23388e5f2d"
    private static let airForegroundAgent = "a66cada49803f39af"
    /// The background subagent's own `sleep 25` calls: one refused, one sent to the background.
    private static let airChildCalls = ["toolu_01WLQQHd5vP4JkBHrxt2Fc8S", "toolu_016xGkpQrffSAoGDMR3SzAFL"]

    func testAirRowsEndWhenTheAgentSaysSo() async {
        let replay = await replay(AcpProbeLogs.air, session: Self.airSession)
        let (snaps, titles) = fold(replay.steps, at: [12, 19, 20, 50])

        // 12 s: the turn still runs. Both subagents have ended; the command runs.
        let at12 = snaps[12]!
        XCTAssertEqual(at12.item(Self.airForegroundAgent)?.outcome, .done, "a foreground subagent is a row too")
        XCTAssertEqual(at12.item(Self.airForegroundAgent)?.title, "Reply PING")
        let agent = at12.item(Self.airBackgroundAgent)
        XCTAssertEqual(agent?.kind, .subagent)
        XCTAssertEqual(agent?.title, "Sleep then PONG")
        XCTAssertEqual(agent?.detail, "Run `sleep 25` with the Bash tool, then reply with the word PONG."
                       + " Do nothing else; do not edit or create any files.")
        XCTAssertEqual(agent?.outcome, .done)
        XCTAssertEqual(agent?.activity, .agentCalls)
        XCTAssertEqual(at12.childIDs(Self.airBackgroundAgent), Self.airChildCalls, "its calls are its activity")
        XCTAssertEqual(at12.childStatus(Self.airBackgroundAgent, Self.airChildCalls[0]), .failed)
        XCTAssertEqual(at12.childStatus(Self.airBackgroundAgent, Self.airChildCalls[1]), .running,
                       "its background sleep still runs: the call returning is not the task ending")
        XCTAssertEqual(agent?.toolUses, 2)

        // 19 s: the turn ended at 13.56; the ended subagent lingers, the command still runs.
        let at19 = snaps[19]!
        XCTAssertEqual(Set(at19.items.map(\.id)), [Self.airBackgroundAgent, Self.airCommand],
                       "one row per command: the async task joined its Bash call's row")
        let command = at19.item(Self.airCommand)
        XCTAssertEqual(command?.kind, .command)
        XCTAssertEqual(command?.title, "Sleep 40s then print bg-done")
        XCTAssertEqual(command?.taskID, "bsdukjyhz")
        XCTAssertEqual(command?.endReported, true)
        XCTAssertNil(command?.endedAt, "the turn's end does not end a background command")
        XCTAssertEqual(at19.item(Self.airBackgroundAgent)?.outcome, .done)
        XCTAssertEqual(at19.childIDs(Self.airBackgroundAgent), Self.airChildCalls)

        // 20 s: the subagent's 8 s linger is over.
        XCTAssertEqual(snaps[20]!.items.map(\.id), [Self.airCommand])
        XCTAssertNil(snaps[20]!.items.first?.endedAt)

        // 50 s: everything reported its end.
        let at50 = snaps[50]!
        XCTAssertFalse(at50.items.isEmpty)
        XCTAssertTrue(at50.items.allSatisfy { $0.endedAt != nil }, at50.items.map(\.id).description)
        XCTAssertEqual(at50.item(Self.airCommand)?.outcome, .done)
        XCTAssertFalse(titles.contains("Claude is working"), "a turn task is no row")
        XCTAssertFalse(titles.contains { $0.hasPrefix("Wait 25") }, "a subagent's background task is no row")

        // A subagent's updates are routed apart and never reach the mirror or the hooks.
        XCTAssertTrue(replay.mirror.contains(Self.airCommand), "the tab's own calls are mirrored")
        for id in Self.airChildCalls {
            XCTAssertFalse(replay.mirror.contains(id), "\(id) is a subagent's call")
            XCTAssertFalse(replay.hookIDs.contains(id), "\(id) is a subagent's call")
            XCTAssertFalse(replay.steps.contains { step in
                switch step.routed {
                case let .own(.toolCall(call, _, _, _, _, _)), let .own(.toolCallUpdate(call, _, _, _, _, _)):
                    call == id
                default: false
                }
            }, "\(id) is handed on as a subagent's, not the tab's")
        }
        XCTAssertTrue(replay.hookIDs.contains(Self.airCommand))

        // ... but their calls reach the PostToolUse arm, and only that: one prompt, one Stop.
        XCTAssertEqual(Set(replay.childHookIDs), Set(Self.airChildCalls))
        XCTAssertEqual(replay.prompts, 1)
        XCTAssertEqual(replay.stops, 1, "a subagent's turn ending is not the tab's Stop")
    }

    /// The mirror's blocks for one tool id: each `tool_use` (name, input) and each `tool_result`'s
    /// `is_error`, in file order.
    private static func blocks(_ mirror: String, id: String) -> (uses: [(String, [String: Any])], errors: [Bool]) {
        var uses: [(String, [String: Any])] = []
        var errors: [Bool] = []
        for line in mirror.split(separator: "\n") {
            guard let obj = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                  let content = (obj["message"] as? [String: Any])?["content"] as? [[String: Any]] else { continue }
            for block in content {
                if block["type"] as? String == "tool_use", block["id"] as? String == id {
                    uses.append((block["name"] as? String ?? "", block["input"] as? [String: Any] ?? [:]))
                }
                if block["type"] as? String == "tool_result", block["tool_use_id"] as? String == id {
                    errors.append(block["is_error"] as? Bool ?? false)
                }
            }
        }
        return (uses, errors)
    }

    /// AIR hides the `Agent` call, so the mirror writes one from the lifecycle: a `tool_use` when the
    /// subagent spawns and its result when it ends. A re-wake (`:generation:N`) is the same call, and
    /// writes no second one.
    func testTheMirrorKeepsAnAgentCallPerAirSubagent() async {
        for (log, session, agents) in [
            (AcpProbeLogs.air, Self.airSession, [Self.airBackgroundAgent, Self.airForegroundAgent]),
            (AcpProbeLogs.admiral, "69b809d1-daf5-4d01-97c3-b2245703af42", ["a96ae506fd95c631d", "abb14181e602b100c"]),
        ] {
            let replay = await replay(log, session: session)
            for id in agents {
                let found = Self.blocks(replay.mirror, id: id)
                XCTAssertEqual(found.uses.count, 1, "\(id): one Agent call, re-wake or not")
                XCTAssertEqual(found.uses.first?.0, "Agent")
                XCTAssertNotNil(found.uses.first?.1["description"] as? String, id)
                XCTAssertNotNil(found.uses.first?.1["prompt"] as? String, id)
                XCTAssertEqual(found.errors, [false], "\(id): one result, not an error")
            }
            XCTAssertFalse(replay.mirror.contains(":generation:"), "a re-wake's id is never a call")
        }
        let air = await replay(AcpProbeLogs.air, session: Self.airSession)
        let pong = Self.blocks(air.mirror, id: Self.airBackgroundAgent).uses.first?.1
        XCTAssertEqual(pong?["description"] as? String, "Sleep then PONG")
        XCTAssertEqual(pong?["prompt"] as? String, "Run `sleep 25` with the Bash tool, then reply with the word PONG."
                       + " Do nothing else; do not edit or create any files.")
    }

    /// Admiral's own initialize capabilities: every row ends, and no `turn` task is a row.
    func testAnAdmiralSessionsRowsAllEnd() async {
        let replay = await replay(AcpProbeLogs.admiral, session: "69b809d1-daf5-4d01-97c3-b2245703af42")
        let (snaps, titles) = fold(replay.steps, at: [12, 50])
        let at12 = snaps[12]!
        XCTAssertEqual(at12.item("toolu_019HWcn4vQfyfbqvTSi16xGk")?.taskID, "bkdwupp1d")
        XCTAssertEqual(at12.item("a96ae506fd95c631d")?.outcome, .done)
        XCTAssertEqual(at12.childIDs("a96ae506fd95c631d"),
                       ["toolu_01V8mrr6e4gKcLG5gdMJkgnp", "toolu_01NQBr4j3Z656irKK95JJDzy"])
        let at50 = snaps[50]!
        XCTAssertFalse(at50.items.isEmpty)
        XCTAssertTrue(at50.items.allSatisfy { $0.endedAt != nil }, at50.items.map(\.id).description)
        XCTAssertFalse(titles.contains("Claude is working"), "a turn task is no row")
        XCTAssertEqual(replay.stops, 1)
    }

    /// A subagent's completed edit and `git commit`, on its own session, land in the tab's
    /// touched-repos log through the real adapter; the tab's Stop runs once, for its own turn.
    func testASubagentsWritesAreTheTabsTouchedRepos() async throws {
        let base = dir.appendingPathComponent("support")
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        let adapter = AcpHookAdapter(base: base, token: "tok", sessionID: "adm", cwd: "/workspace",
                                     runner: RepoRunner())
        let agent = ScriptedAgent()
        let controller = AcpSessionController(
            config: AcpAgentConfig(name: "Probe", launch: AcpCommand(command: "npx"), cwd: "/workspace"),
            connection: JSONRPCConnection(transport: agent, log: { _ in }),
            mirror: TranscriptMirror(url: TranscriptMirror.url(base: dir, session: "adm"), sessionID: "adm",
                                     cwd: "/workspace"),
            mcpServer: nil, hooks: adapter, events: AcpSessionController.Events())
        await controller.start(.new)
        agent.notify(update: .object([
            "sessionUpdate": .string("subagent_spawned"), "subagentSessionId": .string("sub1"),
            "name": .string("Fixer"), "task": .string("Fix it"),
        ]))
        agent.notify(update: .object([
            "sessionUpdate": .string("tool_call"), "toolCallId": .string("toolu_edit"), "title": .string("Edit"),
            "kind": .string("edit"), "status": .string("completed"),
            "locations": .array([.object(["path": .string("/workspace/repo/a.swift")])]),
        ]), session: "sub1")
        agent.notify(update: .object([
            "sessionUpdate": .string("tool_call"), "toolCallId": .string("toolu_git"), "title": .string("git"),
            "kind": .string("execute"), "status": .string("completed"),
            "rawInput": .object(["command": .string("cd /workspace/repo && git commit -m x")]),
        ]), session: "sub1:generation:2")
        let logURL = AdmiralPaths.touchedLog(base: base, token: "tok")
        await until("the subagent's writes are recorded") {
            ((try? String(contentsOf: logURL, encoding: .utf8)) ?? "").split(separator: "\n").count == 2
        }
        let log = try String(contentsOf: logURL, encoding: .utf8)
        XCTAssertEqual(TouchedReposReader.read(base: base, token: "tok").map(\.root), ["/workspace/repo"])
        XCTAssertEqual(log.split(separator: "\n").count, 2, log)
        XCTAssertTrue(log.contains("\"Edit\"") && log.contains("\"Bash\""), log)
        controller.terminate()
    }
}

/// Answers git like a repo at `/workspace/repo` on `main`, and nothing else is a repo.
private final class RepoRunner: CommandRunner, @unchecked Sendable {
    func run(_ argv: [String], cwd: String?, timeout: TimeInterval) -> (code: Int32, stdout: String)? {
        if let i = argv.firstIndex(of: "-C"), i + 1 < argv.count, !argv[i + 1].hasPrefix("/workspace/repo") {
            return (128, "")
        }
        if argv.contains("rev-parse") { return (0, "/workspace/repo\n") }
        if argv.contains("symbolic-ref") { return (0, "main\n") }
        return (1, "")
    }
}

/// The lifecycle rules one at a time, on a bare tracker.
final class AcpBackgroundLifecycleRuleTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_000_000)
    private func at(_ s: Double) -> Date { t0.addingTimeInterval(s) }

    private func bash(_ id: String, background: Bool) -> [AcpUpdate] {
        [.claudeTool(AcpClaudeToolMeta(toolCallID: id, toolName: "Bash", parentToolUseID: nil, response: nil)),
         .toolCall(id: id, title: "Terminal", kind: "execute", status: "pending",
                   rawInput: .object(["command": .string("sleep 9"), "run_in_background": .bool(background)]),
                   locations: [])]
    }

    func testAnEmptyIDIsIgnored() {
        var tracker = AcpBackgroundTracker()
        XCTAssertFalse(tracker.apply(.subagentStarted(id: "", name: "x", task: nil), now: at(0)))
        XCTAssertFalse(tracker.apply(.asyncTaskStarted(id: "", name: "x", taskType: "shell", toolCallID: nil),
                                     now: at(0)))
        XCTAssertFalse(tracker.apply(.subagentState(id: "", state: "completed"), now: at(0)))
        XCTAssertFalse(tracker.apply(.asyncTaskState(id: "", state: "completed"), now: at(0)))
        XCTAssertEqual(tracker.items, [])
    }

    func testSubagentStatesMapToOutcomesAndOthersLeaveItRunning() {
        for (state, outcome) in [("completed", BackgroundItem.Outcome.done), ("failed", .failed),
                                 ("cancelled", .stopped), ("stopped", .stopped), ("killed", .stopped)] {
            var tracker = AcpBackgroundTracker()
            _ = tracker.apply(.subagentStarted(id: "s", name: nil, task: "Line one\nline two"), now: at(0))
            XCTAssertEqual(tracker.items.first?.title, "Subagent")
            XCTAssertEqual(tracker.items.first?.detail, "Line one")
            XCTAssertFalse(tracker.apply(.subagentState(id: "s", state: "running"), now: at(1)))
            XCTAssertFalse(tracker.apply(.subagentState(id: "s", state: "idle"), now: at(1)))
            XCTAssertNil(tracker.items.first?.endedAt)
            XCTAssertTrue(tracker.apply(.subagentState(id: "s", state: state), now: at(2)))
            XCTAssertEqual(tracker.items.first?.outcome, outcome, state)
        }
    }

    /// A re-wake (`:generation:N`) is the same row running again; the turn's end leaves it running.
    func testAReWakeRunsTheSameRowAgainAndAbortLeavesIt() {
        var tracker = AcpBackgroundTracker()
        _ = tracker.apply(.subagentStarted(id: "s", name: "Map", task: "Map it"), now: at(0))
        _ = tracker.apply(.subagentState(id: "s", state: "completed"), now: at(1))
        _ = tracker.apply(.subagentStarted(id: "s:generation:2", name: "Map", task: "<task-notification>"),
                          now: at(2))
        XCTAssertEqual(tracker.items.count, 1)
        XCTAssertNil(tracker.items[0].endedAt)
        XCTAssertNil(tracker.items[0].outcome)
        XCTAssertEqual(tracker.items[0].detail, "Map it", "a re-wake's task-notification is not its task")
        XCTAssertTrue(tracker.items[0].background)
        XCTAssertFalse(tracker.abort(now: at(3)), "the agent reports its end; the turn's end is not it")
        _ = tracker.apply(.subagentState(id: "s:generation:2", state: "completed"), now: at(4))
        XCTAssertEqual(tracker.items[0].outcome, .done)
    }

    /// A task with its call joins that call's row; one without is a row of its own; a turn is none.
    func testAsyncTasksJoinTheirCallsRowOrMakeOne() {
        var tracker = AcpBackgroundTracker()
        bash("toolu_b", background: true).forEach { _ = tracker.apply($0, now: at(0)) }
        XCTAssertEqual(tracker.items.first?.endReported, false)
        _ = tracker.apply(.asyncTaskStarted(id: "task1", name: "Sleep", taskType: "shell", toolCallID: "toolu_b"),
                          now: at(1))
        _ = tracker.apply(.toolCallUpdate(id: "toolu_b", status: "completed", content: nil, locations: []), now: at(1))
        _ = tracker.apply(.asyncTaskStarted(id: "mon1", name: "Watch logs", taskType: "monitor", toolCallID: nil),
                          now: at(1))
        XCTAssertFalse(tracker.apply(.asyncTaskStarted(id: "autonomous-turn-1", name: "Claude is working",
                                                       taskType: "turn", toolCallID: nil), now: at(1)))
        XCTAssertEqual(tracker.items.map(\.id), ["toolu_b", "mon1"])
        XCTAssertEqual(tracker.items.map(\.kind), [.command, .monitor])
        XCTAssertEqual(tracker.items.map(\.taskID), ["task1", "mon1"])
        XCTAssertEqual(tracker.items.map(\.endReported), [true, true])
        XCTAssertEqual(tracker.items[1].title, "Watch logs")
        XCTAssertNil(tracker.items[0].endedAt, "the launching call returning is not the task ending")
        XCTAssertFalse(tracker.abort(now: at(2)))
        _ = tracker.apply(.asyncTaskState(id: "task1", state: "completed"), now: at(3))
        _ = tracker.apply(.asyncTaskState(id: "mon1", state: "killed"), now: at(3))
        XCTAssertEqual(tracker.items.map(\.outcome), [.done, .stopped])
    }

    /// A subagent's own background task: an entry in its activity that runs until the task ends —
    /// also when the task's end arrives after the subagent's — and never a row.
    func testASubagentsBackgroundTaskIsItsActivity() {
        var tracker = AcpBackgroundTracker()
        _ = tracker.apply(.subagentStarted(id: "sub", name: "Sleeper", task: "Sleep"), now: at(0))
        bash("toolu_c", background: true).forEach { _ = tracker.applyChild("sub", $0, now: at(1)) }
        _ = tracker.applyChild("sub", .asyncTaskStarted(id: "bt", name: "Wait", taskType: "shell",
                                                        toolCallID: "toolu_c"), now: at(1))
        _ = tracker.applyChild("sub", .toolCallUpdate(id: "toolu_c", status: "completed", content: nil,
                                                      locations: []), now: at(1))
        _ = tracker.applyChild("sub", .asyncTaskStarted(id: "bt2", name: "Tail", taskType: "monitor",
                                                        toolCallID: nil), now: at(1))
        _ = tracker.apply(.subagentState(id: "sub", state: "completed"), now: at(2))
        XCTAssertEqual(tracker.items.map(\.id), ["sub"], "a subagent's work is no row")
        func status(_ id: String) -> ChatTool.Status? {
            guard case let .tool(tool)? = tracker.children["sub"]?.first(where: { $0.id == id })?.kind else {
                return nil
            }
            return tool.status
        }
        XCTAssertEqual(tracker.children["sub"]?.map(\.id), ["toolu_c", "bt2"])
        XCTAssertEqual(status("toolu_c"), .running)
        XCTAssertTrue(tracker.applyChild("sub", .asyncTaskState(id: "bt", state: "completed"), now: at(3)))
        XCTAssertEqual(status("toolu_c"), .completed)
        XCTAssertTrue(tracker.apply(.asyncTaskState(id: "bt2", state: "failed"), now: at(3)),
                      "its end found by task id, whichever session says it")
        XCTAssertEqual(status("bt2"), .failed)
        XCTAssertEqual(tracker.items[0].toolUses, 2)
    }

    func testAChildUpdateForNoRowIsIgnored() {
        var tracker = AcpBackgroundTracker()
        XCTAssertFalse(bash("toolu_x", background: true).map { tracker.applyChild("nobody", $0, now: at(0)) }
            .contains(true))
        XCTAssertEqual(tracker.items, [])
        XCTAssertEqual(tracker.callCount, 0)
    }
}
