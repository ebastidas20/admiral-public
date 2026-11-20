import XCTest
@testable import AdmiralCore

/// The five `schedule_*` bridge tools, driven the way a tab calls them.
@MainActor
final class ScheduleToolsTests: XCTestCase {
    private var base: URL!
    private var backend: FakeScheduleBackend!
    private var scheduler: SchedulerService!
    private var manager: SessionManager!
    private var bridge: BridgeCore!
    private var server: MCPServer!

    override func setUp() async throws {
        base = FileManager.default.temporaryDirectory.appendingPathComponent("schedule-tools-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        manager = SessionManager(host: FakeTerminalHost(), claudeHome: base.appendingPathComponent("claude"),
                                     executablePath: "/bin/echo", supportDir: base)
        manager.register(AgentSession(callsign: "alice", cwd: "/a", token: "A"), handle: FakeTerminalHost.Handle(pid: 1))
        let agents = [AcpAgentConfig(name: "Box", launch: AcpCommand(command: "agent-acp"), cwd: "/work",
                                     workspace: .elsewhere(exec: nil)),
                      AcpAgentConfig(name: "Other", launch: AcpCommand(command: "other-acp"), cwd: "/other",
                                     workspace: .elsewhere(exec: nil))]
        manager.acpAgents = { agents }
        var acp = AgentSession(callsign: "boxer", cwd: "/work", token: "B")
        acp.backend = .acp(agentName: "Box")
        manager.register(acp)
        backend = FakeScheduleBackend(dir: base)
        scheduler = SchedulerService(store: ScheduleStore(base: base), backend: backend,
                                     runConfig: TabRun.Config(busySeenTimeout: 0.05, turnTimeout: 0.3, pollInterval: 0.002,
                                                              injectReadyTimeout: 0.05, injectVerifyTimeout: 0.05),
                                     providers: { [CCSwitchProvider(id: "p-kimi", name: "Kimi", env: [:])] },
                                     agents: { agents })
        bridge = BridgeCore(manager: manager)
        bridge.scheduler = scheduler
        server = MCPServer(bridge: bridge)
    }
    override func tearDown() async throws { try? FileManager.default.removeItem(at: base) }

    private func call(_ tool: String, _ args: [String: Any] = [:],
                      token: String = "A") -> (text: String, isError: Bool) {
        let request: [String: Any] = ["jsonrpc": "2.0", "id": 1, "method": "tools/call",
                                      "params": ["name": tool, "arguments": args]]
        let data = server.handle(requestData: try! JSONSerialization.data(withJSONObject: request), sessionToken: token)
        let result = ((try? JSONSerialization.jsonObject(with: data)) as? [String: Any])?["result"] as? [String: Any] ?? [:]
        let text = (result["content"] as? [[String: Any]])?.first?["text"] as? String ?? ""
        return (text, result["isError"] as? Bool ?? true)
    }

    private func settle() async {
        for task in scheduler.tasks.values { await task.value }
    }

    @discardableResult
    private func create(_ name: String = "night report", extra: [String: Any] = [:]) -> (text: String, isError: Bool) {
        var args: [String: Any] = ["name": name, "cron": "0 9 * * *", "cwd": base.path, "prompt": "write the report"]
        args.merge(extra) { $1 }
        return call("schedule_set", args)
    }

    func testTheToolsAreListed() {
        let names = Set(MCPServer.tools.compactMap { $0["name"] as? String })
        XCTAssertTrue(["schedule_list", "schedule_set", "schedule_delete", "schedule_run", "schedule_history"]
            .allSatisfy(names.contains))
    }

    func testSetCreatesTheScheduleAndAnswersWithItsNextRuns() {
        let result = create()
        XCTAssertFalse(result.isError, result.text)
        XCTAssertTrue(result.text.contains("created schedule night-report"), result.text)
        XCTAssertTrue(result.text.contains("Every day at 9:00"), result.text)
        XCTAssertTrue(result.text.contains("next runs"), result.text)
        XCTAssertEqual(scheduler.store.all().map(\.name), ["night-report"])
    }

    func testSetTakesACustomModel() {
        XCTAssertFalse(create(extra: ["provider": "Kimi"]).isError)
        XCTAssertEqual(scheduler.store.all().first?.provider, "Kimi")
        XCTAssertTrue(call("schedule_list").text.contains("Kimi"))
    }

    /// A schedule names the claude model (default opus) and effort its runs launch with, and
    /// both show in the list.
    func testSetTakesAModelAndEffort() {
        let result = create(extra: ["model": "fable", "effort": "xhigh"])
        XCTAssertFalse(result.isError, result.text)
        XCTAssertEqual(scheduler.store.all().first?.model, "fable")
        XCTAssertEqual(scheduler.store.all().first?.effort, "xhigh")
        XCTAssertTrue(result.text.contains("model fable"), result.text)
        let list = call("schedule_list").text
        XCTAssertTrue(list.contains("model fable"), list)
        XCTAssertTrue(list.contains("effort xhigh"), list)
    }

    func testSetRefusesAnUnknownModelOrEffort() {
        let result = create(extra: ["model": "gpt-5", "effort": "ultra"])
        XCTAssertTrue(result.isError)
        XCTAssertTrue(result.text.contains("sonnet"), result.text)
        XCTAssertTrue(result.text.contains("xhigh"), result.text)
    }

    func testSetListsEveryProblem() {
        let result = call("schedule_set", ["name": "x", "cron": "61 * * * *", "cwd": "/no/such/folder", "prompt": ""])
        XCTAssertTrue(result.isError)
        for fragment in ["minute", "/no/such/folder", "prompt"] {
            XCTAssertTrue(result.text.contains(fragment), "\(fragment) missing from: \(result.text)")
        }
    }

    func testListShowsWhatIsScheduled() {
        XCTAssertEqual(call("schedule_list").text, "(no schedules)")
        create()
        let list = call("schedule_list").text
        for fragment in ["night-report", "Every day at 9:00", "0 9 * * *", "next", base.path, "scratch"] {
            XCTAssertTrue(list.contains(fragment), "\(fragment) missing from: \(list)")
        }
    }

    func testRunStartsARunAndHistoryShowsIt() async {
        create()
        let run = call("schedule_run", ["name": "night-report"])
        XCTAssertFalse(run.isError, run.text)
        XCTAssertTrue(run.text.contains("@night-report"), run.text)
        await settle()
        let history = call("schedule_history", ["name": "night-report"])
        XCTAssertFalse(history.isError, history.text)
        let runID = try? XCTUnwrap(scheduler.store.runs(for: scheduler.store.all()[0].id).first?.id)
        XCTAssertTrue(history.text.contains(runID ?? "?"), history.text)
        XCTAssertTrue(history.text.contains("succeeded"), history.text)
        XCTAssertTrue(history.text.contains("now"), history.text)
    }

    /// One run's detail is read from its session's transcript: nothing of it was copied into
    /// the index.
    func testHistoryForOneRunReadsItsReplyAndOutputFromTheTranscript() async throws {
        create(extra: ["output_schema": SchedulerServiceTests.schema])
        backend.outputStatus = .fulfilled
        _ = call("schedule_run", ["name": "night-report"])
        await settle()
        let opened = try XCTUnwrap(backend.opened.first)
        let transcript = backend.transcriptPath(sessionID: opened.sessionID, cwd: base.path)
        let lines = [
            #"{"type":"assistant","message":{"role":"assistant","content":[{"type":"text","text":"Report written."}]}}"#,
            #"{"type":"assistant","message":{"role":"assistant","content":[{"type":"tool_use","id":"t1","name":"mcp__bridge__set_structured_output","input":{"type":"output","output":"{\"summary\":\"all green\"}"}}]}}"#,
        ]
        let handle = try XCTUnwrap(FileHandle(forWritingAtPath: transcript))
        handle.seekToEndOfFile()
        handle.write(Data(lines.map { $0 + "\n" }.joined().utf8))
        handle.closeFile()
        let runID = try XCTUnwrap(scheduler.store.runs(for: scheduler.store.all()[0].id).first?.id)
        let detail = call("schedule_history", ["run_id": runID])
        XCTAssertFalse(detail.isError, detail.text)
        XCTAssertTrue(detail.text.contains("Report written."), detail.text)
        XCTAssertTrue(detail.text.contains(#"{"summary":"all green"}"#), detail.text)
    }

    func testDeleteRemovesTheSchedule() {
        create()
        XCTAssertFalse(call("schedule_delete", ["name": "night-report"]).isError)
        XCTAssertEqual(scheduler.store.all(), [])
        XCTAssertTrue(call("schedule_delete", ["name": "night-report"]).isError)
    }

    func testRunNamesAnUnknownSchedule() {
        XCTAssertTrue(call("schedule_run", ["name": "nope"]).isError)
    }

    func testWithoutASchedulerTheToolsSaySo() {
        bridge.scheduler = nil
        let result = call("schedule_list")
        XCTAssertTrue(result.isError)
        XCTAssertTrue(result.text.contains("not available"), result.text)
    }

    func testSetRunsOnAnAgentAndTheListSaysSo() {
        let result = call("schedule_set", ["name": "box-report", "cron": "0 9 * * *", "prompt": "go", "agent": "box"])
        XCTAssertFalse(result.isError, result.text)
        XCTAssertTrue(result.text.contains("in /work (agent Box)"), result.text)
        XCTAssertTrue(call("schedule_list").text.contains("agent Box"))
    }

    func testSetRefusesClaudeFlagsWithAnAgent() {
        let result = call("schedule_set", ["name": "box-report", "cron": "0 9 * * *", "prompt": "go",
                                           "agent": "Box", "model": "haiku"])
        XCTAssertTrue(result.isError)
        XCTAssertTrue(result.text.contains("model applies only to Claude Code runs"), result.text)
    }

    func testHistoryNamesTheAgentARunWasOn() async {
        _ = call("schedule_set", ["name": "box-report", "cron": "0 9 * * *", "prompt": "go", "agent": "Box"])
        _ = call("schedule_run", ["name": "box-report"])
        await settle()
        let history = call("schedule_history", ["name": "box-report"])
        XCTAssertTrue(history.text.contains("on Box"), history.text)
    }

    // MARK: - An ACP caller keeps to its own agent

    private func set(_ name: String, _ extra: [String: Any], token: String) -> (text: String, isError: Bool) {
        var args: [String: Any] = ["name": name, "cron": "0 9 * * *", "prompt": "go"]
        args.merge(extra) { $1 }
        return call("schedule_set", args, token: token)
    }

    func testAnACPCallerSetDefaultsToItsOwnAgent() {
        let result = set("mine", [:], token: "B")
        XCTAssertFalse(result.isError, result.text)
        XCTAssertTrue(result.text.contains("(agent Box)"), result.text)
        XCTAssertFalse(set("mine2", ["agent": "box"], token: "B").isError)
        XCTAssertTrue(call("schedule_list", token: "B").text.contains("agent Box"))
    }

    func testAnACPCallerCannotSetOntoAnotherAgentOrClaudeCode() {
        for agent in ["Other", ""] {
            let result = set("theirs", ["agent": agent, "cwd": base.path], token: "B")
            XCTAssertTrue(result.isError, agent)
            XCTAssertTrue(result.text.contains("only on its own agent (Box)"), result.text)
        }
        XCTAssertTrue(call("schedule_list").text.contains("(no schedules)"))
    }

    func testAnACPCallerCannotTouchAScheduleOnAnotherTarget() {
        XCTAssertFalse(create("claude-job").isError)
        XCTAssertFalse(set("other-job", ["agent": "Other"], token: "A").isError)
        for name in ["claude-job", "other-job"] {
            for result in [call("schedule_run", ["name": name], token: "B"),
                           call("schedule_delete", ["name": name], token: "B"),
                           set(name, ["prompt": "changed"], token: "B")] {
                XCTAssertTrue(result.isError, name)
                XCTAssertTrue(result.text.contains("only on its own agent (Box)"), result.text)
            }
            XCTAssertTrue(call("schedule_list", token: "B").text.contains(name))
        }
    }

    func testAnACPCallerMayRunAndDeleteItsOwnAgentsSchedule() async {
        XCTAssertFalse(set("mine", [:], token: "B").isError)
        XCTAssertFalse(call("schedule_run", ["name": "mine"], token: "B").isError)
        await settle()
        XCTAssertFalse(call("schedule_delete", ["name": "mine"], token: "B").isError)
    }

    func testAnACPCallerWhoseAgentIsGoneIsRefused() {
        XCTAssertFalse(set("mine", [:], token: "B").isError)
        manager.acpAgents = { [] }
        let setResult = set("mine", ["prompt": "changed"], token: "B")
        XCTAssertTrue(setResult.isError)
        XCTAssertTrue(setResult.text.contains("no ACP agent named \"Box\""), setResult.text)
        let run = call("schedule_run", ["name": "mine"], token: "B")
        XCTAssertTrue(run.isError)
        XCTAssertTrue(run.text.contains("no ACP agent named \"Box\""), run.text)
    }

    func testAnACPCallerCannotRenameOntoAClaudeCodeSchedule() {
        XCTAssertFalse(create("claude-job").isError)
        XCTAssertFalse(set("mine", [:], token: "B").isError)
        let result = set("mine", ["new_name": "claude-job"], token: "B")
        XCTAssertTrue(result.isError, result.text)
        let list = call("schedule_list").text
        XCTAssertTrue(list.contains("mine"), list)
        XCTAssertTrue(list.contains("claude-job"), list)
        XCTAssertTrue(list.contains("folder \(base.path)"), list)
        XCTAssertTrue(list.contains("model opus"), list)
    }

    func testAPTYCallerKeepsFullChoice() {
        XCTAssertFalse(create("on-claude").isError)
        XCTAssertFalse(set("on-box", ["agent": "Box"], token: "A").isError)
        XCTAssertFalse(set("on-other", ["agent": "Other"], token: "A").isError)
        XCTAssertFalse(set("on-box", ["agent": "", "cwd": base.path], token: "A").isError)
        XCTAssertFalse(set("on-box", ["agent": "Other"], token: "A").isError)
        let list = call("schedule_list", token: "A").text
        XCTAssertTrue(list.contains("agent Other") && list.contains("model opus"), list)
    }

    /// The bridge's `delete_acp_agent` refuses an agent a schedule runs on, as Settings does.
    func testDeletingAnAgentOverTheBridgeIsRefusedWhileASchedulesUsesIt() {
        bridge.saveAcpAgents = { _ in XCTFail("an agent a schedule uses must not be deleted") }
        XCTAssertFalse(set("on-other", ["agent": "Other"], token: "A").isError)
        let refused = bridge.deleteAcpAgent(named: "Other")
        XCTAssertFalse(refused.ok)
        XCTAssertTrue(refused.message.contains("Schedules run on this agent: on-other"), refused.message)
    }

    func testTheOperatorKeepsFullChoice() {
        XCTAssertTrue(bridge.scheduleSet(ScheduleSpec(name: "op-box", cron: "0 9 * * *", prompt: "go",
                                                       agent: "Other")).ok)
        XCTAssertTrue(bridge.scheduleSet(ScheduleSpec(name: "op-box", prompt: "again")).ok)
        XCTAssertTrue(bridge.scheduleSet(ScheduleSpec(name: "op-claude", cron: "0 9 * * *", cwd: base.path,
                                                      prompt: "go")).ok)
        XCTAssertTrue(bridge.scheduleDelete(name: "op-box").ok)
    }
}
