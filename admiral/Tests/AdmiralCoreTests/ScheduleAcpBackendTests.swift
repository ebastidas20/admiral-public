import XCTest
@testable import AdmiralCore

/// The SessionManager side of a scheduled run on an ACP agent: the tab it opens, the schema it
/// carries, where its transcript is — against a scripted agent, never a real one.
@MainActor
final class ScheduleAcpBackendTests: XCTestCase {
    private var base: URL!
    private var defaults: UserDefaults!
    private var manager: SessionManager!
    private var launched: [ScriptedAgent] = []
    /// The agent the next launch hands out; a default one when nil.
    private var next: ScriptedAgent?
    private var box: AcpAgentConfig!

    override func setUp() async throws {
        try await super.setUp()
        base = FileManager.default.temporaryDirectory.appendingPathComponent("sched-acp-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        let suite = "sched-acp-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suite)
        defaults.removePersistentDomain(forName: suite)
        manager = SessionManager(
            host: FakeTerminalHost(), claudeHome: base.appendingPathComponent("claude"), executablePath: "/bin/echo",
            appearanceStore: SessionAppearanceStore(defaults: defaults),
            openSessionsStore: OpenSessionsStore(defaults: defaults), supportDir: base,
            touchedReposStore: TouchedReposStore(defaults: defaults))
        // A folder absent on this Mac, like a container path.
        box = AcpAgentConfig(name: "Box", launch: AcpCommand(command: "agent-acp"),
                             cwd: "/nonexistent-\(UUID().uuidString)/work", workspace: .elsewhere(exec: nil),
                             defaultConfigOptions: ["mode": "bypassPermissions"])
        manager.acpAgents = { [unowned self] in [box] }
        manager.acpRunnerFactory = { _ in nil }
        launched = []
        manager.acpTransportFactory = { [unowned self] _, _ in
            let agent = next ?? ScriptedAgent()
            next = nil
            launched.append(agent)
            return agent
        }
    }

    override func tearDown() {
        manager.terminateAll()
        try? FileManager.default.removeItem(at: base)
    }

    private func until(_ what: String, timeout: TimeInterval = 3, file: StaticString = #filePath,
                       line: UInt = #line, _ condition: () -> Bool) async {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() > deadline { return XCTFail("timed out waiting for \(what)", file: file, line: line) }
            try? await Task.sleep(nanoseconds: 2_000_000)
        }
    }

    private let schema = JSONValue.object(["type": .string("object"), "properties": .object([:]),
                                           "required": .array([]), "additionalProperties": .bool(false)])

    /// An agent run opens an ACP scratch tab named after the schedule, in the folder as the agent
    /// sees it; its transcript is the mirror; the agent's starting options are applied as for
    /// any new session.
    func testAnAgentRunOpensAnACPTabOnTheMirrorWithItsStartingOptions() async throws {
        let agent = ScriptedAgent()
        let options = try JSONDecoder().decode(JSONValue.self, from: Data(AcpConfigOptionsTests.claudeAgentACP.utf8))
        agent.on("session/new") { _ in .result(options) }
        next = agent
        let tab = try manager.openRunTab(name: "nightly", cwd: box.cwd, scratch: true, target: .agent(box),
                                         outputSchema: nil).get()
        let session = try XCTUnwrap(manager.sessions.first { $0.id == tab.id })
        XCTAssertEqual(session.backend, .acp(agentName: "Box"))
        XCTAssertEqual(session.displayTitle, "nightly")
        XCTAssertTrue(session.scratch)
        XCTAssertEqual(session.cwd, box.cwd)
        let sid = try XCTUnwrap(tab.sessionID)
        XCTAssertEqual(manager.transcriptPath(tabID: tab.id), manager.mirrorPath(sessionID: sid))
        XCTAssertEqual(manager.tabs(named: "nightly").map(\.id), [tab.id])
        await until("handshake") { manager.sessions.first { $0.id == tab.id }?.status == .idle }
        XCTAssertEqual(launched.last?.params(of: "session/set_config_option").first?["value"]?.stringValue,
                       "bypassPermissions")
    }

    /// An agent reached over a WebSocket (no launch command) runs a schedule the same way: the run
    /// opens its tab through the agent's own transport, in the folder as the agent sees it.
    func testAWebSocketAgentRunsAScheduleThroughItsOwnTransport() async throws {
        let served = AcpAgentConfig(name: "Served", transport: .webSocket, launch: AcpCommand(command: ""),
                                    url: "ws://agent.example:9000/acp", cwd: "/srv/work",
                                    workspace: .elsewhere(exec: nil))
        manager.acpAgents = { [served] }
        var transports: [AcpTransportKind] = []
        manager.acpTransportFactory = { [unowned self] config, _ in
            transports.append(config.transport)
            let agent = ScriptedAgent()
            launched.append(agent)
            return agent
        }
        let tab = try manager.openRunTab(name: "nightly", cwd: served.cwd, scratch: true, target: .agent(served),
                                         outputSchema: nil).get()
        let session = try XCTUnwrap(manager.sessions.first { $0.id == tab.id })
        XCTAssertEqual(session.backend, .acp(agentName: "Served"))
        XCTAssertEqual(session.cwd, "/srv/work")
        XCTAssertEqual(transports, [.webSocket])
        await until("handshake") { manager.sessions.first { $0.id == tab.id }?.status == .idle }
    }

    /// An agent answers a schema only through the bridge tool: without the session bridge the
    /// run's tab is refused up front; with it, the schema is set before the first prompt.
    func testASchemaRunOnAnAgentNeedsTheSessionBridge() throws {
        manager.sessionBridgeRunning = { false }
        let refused = manager.openRunTab(name: "nightly", cwd: box.cwd, scratch: true, target: .agent(box),
                                         outputSchema: schema)
        guard case let .failure(error) = refused else { return XCTFail("opened: \(refused)") }
        XCTAssertEqual(error.message, SessionManager.schemaNeedsBridge)
        XCTAssertTrue(manager.sessions.isEmpty)

        manager.sessionBridgeRunning = { true }
        let tab = try manager.openRunTab(name: "nightly", cwd: box.cwd, scratch: true, target: .agent(box),
                                         outputSchema: schema).get()
        XCTAssertEqual(OutputSchemaStore.schema(base: base, session: try XCTUnwrap(tab.sessionID)), schema)
    }

    /// An agent that cannot be launched opens no tab; the reason is the run's note.
    func testAnAgentThatCannotLaunchOpensNoTab() {
        struct Missing: Error {}
        manager.acpTransportFactory = { _, _ in throw Missing() }
        let refused = manager.openRunTab(name: "nightly", cwd: box.cwd, scratch: true, target: .agent(box),
                                         outputSchema: nil)
        guard case let .failure(error) = refused else { return XCTFail("opened: \(refused)") }
        XCTAssertTrue(error.message.hasPrefix("could not launch Box"), error.message)
        XCTAssertTrue(manager.sessions.isEmpty)
    }

    /// A claude run is unchanged: a PTY tab carrying its flags.
    func testAClaudeRunStillOpensAPTYTab() throws {
        let tab = try manager.openRunTab(name: "nightly", cwd: base.path, scratch: true,
                                         target: .claude(provider: nil, model: "opus", effort: nil),
                                         outputSchema: nil).get()
        XCTAssertEqual(manager.sessions.first { $0.id == tab.id }?.backend, .pty)
    }

    /// A scheduled run on an agent, through the real SessionManager: one prompt, never retyped;
    /// the turn's end ends the run; its detail reads the reply from the mirror.
    func testAScheduledRunOnAnAgentIsDeliveredOnceAndEndsWithTheTurn() async throws {
        let agent = ScriptedAgent()
        next = agent
        let store = ScheduleStore(base: base)
        let scheduler = SchedulerService(
            store: store, backend: manager,
            runConfig: TabRun.Config(busySeenTimeout: 0.05, turnTimeout: 10, pollInterval: 0.01,
                                     injectReadyTimeout: 0.05, injectVerifyTimeout: 0.05),
            providers: { [] }, agents: { [unowned self] in [box] })
        _ = try scheduler.set(ScheduleSpec(name: "nightly", cron: "0 9 * * *", prompt: "write the report",
                                           agent: "box")).get()
        let run = try scheduler.runNow(name: "nightly").get()
        XCTAssertEqual(run.agent, "Box")
        await until("prompt") { agent.heldPrompts == 1 }
        agent.say("Report written.")
        agent.endPrompt()
        for task in scheduler.tasks.values { await task.value }
        let ended = try XCTUnwrap(store.runs(for: try XCTUnwrap(store.all().first).id).first)
        XCTAssertEqual(ended.status, .succeeded, ended.note ?? "")
        XCTAssertEqual(agent.prompts().count, 1, "acceptance is delivery: never retyped")
        let detail = try XCTUnwrap(scheduler.detail(runID: ended.id))
        XCTAssertEqual(detail.transcriptPath, manager.mirrorPath(sessionID: try XCTUnwrap(ended.sessionID)))
        XCTAssertTrue(detail.result?.reply.contains("Report written.") == true, detail.result?.reply ?? "nil")
    }
}
