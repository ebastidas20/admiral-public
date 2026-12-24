import Combine
import XCTest
@testable import AdmiralCore

/// ACP tabs inside `SessionManager`: commission, persistence, status, input, restore, fork,
/// delete and import — each against a scripted agent handed out by the transport factory.
@MainActor
final class SessionManagerAcpTests: XCTestCase {
    private var base: URL!
    private var defaults: UserDefaults!
    private var manager: SessionManager!
    /// Agents handed out by the transport factory, in launch order. Each launch takes the
    /// next from `scripted`, or a default agent when the list runs out.
    private var scripted: [ScriptedAgent] = []
    private var launched: [ScriptedAgent] = []
    private var launchedConfigs: [AcpAgentConfig] = []
    private var launchedLogs: [URL] = []
    /// Folder the agent works in — absent on this Mac, like a container path.
    private let agentCwd = "/nonexistent-\(UUID().uuidString)/workspace"
    private var sandbox: AcpAgentConfig!
    /// What the tab's exec runner is (`acpRunnerFactory`); nil = the agent has no exec.
    /// A fake, so no test ever spawns `docker exec`.
    private var execRunner: ExecFake?

    /// Answers like an environment with git (on `feature-x`) and gh, logged in or not.
    private final class ExecFake: CommandRunner, @unchecked Sendable {
        private let lock = NSLock()
        private var _calls: [[String]] = []
        var calls: [[String]] { lock.withLock { _calls } }
        let ghAuthed: Bool
        let defaultTimeout: TimeInterval = 5

        /// What `git ls-files` prints; nil = it fails (not a repo).
        var lsFiles: String? {
            get { lock.withLock { _lsFiles } }
            set { lock.withLock { _lsFiles = newValue } }
        }
        private var _lsFiles: String?

        init(ghAuthed: Bool = true, lsFiles: String? = nil) {
            self.ghAuthed = ghAuthed
            _lsFiles = lsFiles
        }

        func run(_ argv: [String], cwd: String?, timeout: TimeInterval) -> (code: Int32, stdout: String)? {
            lock.withLock { _calls.append(argv) }
            if argv.contains("ls-files") { return lsFiles.map { (0, $0) } ?? (128, "") }
            if argv == ["gh", "auth", "status"] { return (ghAuthed ? 0 : 1, "") }
            if argv.contains("--version") { return (0, "") }
            if argv.contains("symbolic-ref") { return (0, "feature-x\n") }
            return (1, "")
        }
    }

    private let fork: JSONValue = .object(["sessionCapabilities": .object(["fork": .object([:])])])
    private let close: JSONValue = .object(["sessionCapabilities": .object(["close": .object([:])])])
    private let resume: JSONValue = .object(["sessionCapabilities": .object(["resume": .object([:])])])
    private let list: JSONValue = .object(["sessionCapabilities": .object(["list": .object([:])])])

    override func setUp() async throws {
        try await super.setUp()
        base = FileManager.default.temporaryDirectory.appendingPathComponent("acp-mgr-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        let suite = "acp-mgr-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suite)
        defaults.removePersistentDomain(forName: suite)
        manager = SessionManager(
            host: FakeTerminalHost(), claudeHome: base, executablePath: "/bin/echo",
            appearanceStore: SessionAppearanceStore(defaults: defaults),
            openSessionsStore: OpenSessionsStore(defaults: defaults), supportDir: base,
            touchedReposStore: TouchedReposStore(defaults: defaults))
        sandbox = AcpAgentConfig(name: "Sandbox", launch: AcpCommand(command: "docker", args: ["exec", "-i", "c", "agent"]),
                             cwd: agentCwd, workspace: .elsewhere(exec: AcpCommand(command: "docker", args: ["exec", "c"])),
                             mcpCallbackURL: "http://host.docker.internal:4142")
        scripted = []
        launched = []
        launchedConfigs = []
        launchedLogs = []
        manager.acpAgents = { [unowned self] in [sandbox] }
        execRunner = ExecFake()
        manager.acpRunnerFactory = { [unowned self] _ in execRunner }
        manager.acpTransportFactory = { [unowned self] config, log in
            let agent = scripted.isEmpty ? ScriptedAgent() : scripted.removeFirst()
            launched.append(agent)
            launchedConfigs.append(config)
            launchedLogs.append(log)
            return agent
        }
    }

    override func tearDown() {
        manager.terminateAll()
        try? FileManager.default.removeItem(at: base)
    }

    // MARK: - Helpers

    private func until(
        _ what: String = "condition", timeout: TimeInterval = 3,
        file: StaticString = #filePath, line: UInt = #line,
        _ condition: () -> Bool
    ) async {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() > deadline { return XCTFail("timed out waiting for \(what)", file: file, line: line) }
            try? await Task.sleep(nanoseconds: 2_000_000)
        }
    }

    private func session(_ id: UUID) -> AgentSession? { manager.sessions.first { $0.id == id } }

    /// A commissioned ACP tab whose handshake finished (status `.idle`).
    private func readyTab(
        _ agent: ScriptedAgent = ScriptedAgent(), callsign: String = "fix-bug"
    ) async -> AgentSession {
        scripted.append(agent)
        let s = manager.commissionACP(agent: sandbox, callsign: callsign)
        await until("handshake") { session(s.id)?.status == .idle }
        return session(s.id) ?? s
    }

    /// An agent whose `session/new` advertises claude-agent-acp's `mode` and `model` options.
    private func advertisingAgent() -> ScriptedAgent {
        let agent = ScriptedAgent()
        let result = (try? JSONDecoder().decode(
            JSONValue.self, from: Data(AcpConfigOptionsTests.claudeAgentACP.utf8))) ?? .null
        agent.on("session/new") { _ in .result(result) }
        return agent
    }

    private func lines(_ url: URL) -> [String] {
        ((try? String(contentsOf: url, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
    }

    // MARK: - Live command output

    /// A command's output on `_meta.terminal_output`, as claude-agent-acp streams it.
    private func output(_ agent: ScriptedAgent, _ data: String, call: String = "t1", status: String? = nil) {
        var update: [String: JSONValue] = [
            "sessionUpdate": .string("tool_call_update"), "toolCallId": .string(call),
            "_meta": .object(["terminal_output": .object(["terminal_id": .string(call), "data": .string(data)])]),
        ]
        if let status { update["status"] = .string(status) }
        agent.notify(update: .object(update))
    }

    private func closeCall(_ agent: ScriptedAgent, _ call: String = "t1", status: String = "completed") {
        agent.notify(update: .object([
            "sessionUpdate": .string("tool_call_update"), "toolCallId": .string(call), "status": .string(status),
        ]))
    }

    func testLiveOutputIsCoalescedThenDroppedWhenTheCallCompletes() async {
        var flushes: [@MainActor () -> Void] = []
        manager.acpLiveFlushScheduler = { flushes.append($0) }
        let agent = ScriptedAgent()
        let s = await readyTab(agent)
        // The environment probe publishes the tab once, some time after the handshake.
        await until("environment probed") { session(s.id)?.acpCapabilities?.ghAuthed != nil }
        var publishes = 0
        let watch = manager.$sessions.dropFirst().sink { _ in publishes += 1 }
        defer { watch.cancel() }
        for chunk in ["a", "b", "c", "d"] { output(agent, chunk) }
        await until("every chunk buffered") { manager.acpLivePending[s.id]?["t1"] == "abcd" }
        XCTAssertEqual(publishes, 0, "chunks never publish the session on their own")
        XCTAssertEqual(flushes.count, 1, "one flush for a burst")
        XCTAssertEqual(session(s.id)?.acpLiveOutput, [:], "nothing published before the flush")
        let before = session(s.id)?.lastActivityAt
        flushes.removeFirst()()
        XCTAssertEqual(publishes, 1, "the burst is one publish")
        XCTAssertEqual(session(s.id)?.acpLiveOutput, ["t1": "abcd"])
        XCTAssertNotEqual(session(s.id)?.lastActivityAt, before, "the flush stamps the activity")
        output(agent, "e")
        await until("next burst scheduled") { flushes.count == 1 }
        flushes.removeFirst()()
        XCTAssertEqual(session(s.id)?.acpLiveOutput, ["t1": "abcde"])
        closeCall(agent)
        await until("completed call dropped") { session(s.id)?.acpLiveOutput.isEmpty == true }
        // A straggling chunk on its own notification after the close opens nothing again.
        output(agent, "late")
        output(agent, "other", call: "t2")
        await until("the next call's chunk buffered") { manager.acpLivePending[s.id]?["t2"] == "other" }
        XCTAssertNil(manager.acpLivePending[s.id]?["t1"])
    }

    // MARK: - Activity stamp

    /// An `available_commands_update` naming one command: each is a visible change to the tab.
    nonisolated private static func commands(_ agent: ScriptedAgent, _ name: String, session: String = "s1") {
        agent.notify(update: .object([
            "sessionUpdate": .string("available_commands_update"),
            "availableCommands": .array([.object(["name": .string(name), "description": .string("")])]),
        ]), session: session)
    }

    func testABurstOfUpdatesStampsActivityOncePerFiveSeconds() async {
        var now = Date(timeIntervalSince1970: 2_000_000)
        manager.now = { now }
        let agent = ScriptedAgent()
        let s = await readyTab(agent)
        await until("environment probed") { session(s.id)?.acpCapabilities?.ghAuthed != nil }
        var stamps: [Date?] = []
        let watch = manager.$sessions.dropFirst().sink { all in
            stamps.append(all.first { $0.id == s.id }?.lastActivityAt)
        }
        defer { watch.cancel() }

        for (i, offset) in [0.0, 1, 2, 4.9].enumerated() {
            now = Date(timeIntervalSince1970: 2_000_000 + offset)
            Self.commands(agent, "c\(i)")
            await until("update \(i) applied") { session(s.id)?.acpCommands.first?.name == "c\(i)" }
        }
        XCTAssertEqual(stamps.count, 4, "each update publishes its commands")
        XCTAssertEqual(Set(stamps), [Date(timeIntervalSince1970: 2_000_000)],
                       "a burst within 5 s stamps the activity once")

        now = Date(timeIntervalSince1970: 2_000_006)
        Self.commands(agent, "later")
        await until("stamped again") { session(s.id)?.lastActivityAt == now }
    }

    func testAReplayedUpdateStampsNoActivity() async throws {
        let local = UUID().uuidString.lowercased()
        let agent = ScriptedAgent(capabilities: .object(["loadSession": .bool(true)]))
        agent.on("session/load") { [agent] p in
            Self.commands(agent, "old", session: p["sessionId"]?.stringValue ?? "")
            return .result(.null)
        }
        scripted.append(agent)
        let record = OpenSessionRecord(cwd: agentCwd, sessionID: local, callsign: "c",
                                       acpAgentName: "Sandbox", acpSessionID: "acp-1")
        let s = manager.restoreACP(record, agent: sandbox, acpSessionID: "acp-1")
        await until("restored") { session(s.id)?.status == .idle }
        await until("replay applied") { session(s.id)?.acpCommands.first?.name == "old" }
        XCTAssertNil(session(s.id)?.lastActivityAt, "history is not activity")
    }

    func testLiveOutputKeepsTheLast8KBAndFailedCallsDropIt() async {
        var flushes: [@MainActor () -> Void] = []
        manager.acpLiveFlushScheduler = { flushes.append($0) }
        let agent = ScriptedAgent()
        let s = await readyTab(agent)
        output(agent, String(repeating: "x", count: 9000) + "END")
        await until("flush scheduled") { flushes.count == 1 }
        flushes.removeFirst()()
        let kept = session(s.id)?.acpLiveOutput["t1"] ?? ""
        XCTAssertEqual(kept.utf8.count, 8 * 1024)
        XCTAssertTrue(kept.hasSuffix("END"))
        closeCall(agent, status: "failed")
        await until("failed call dropped") { session(s.id)?.acpLiveOutput.isEmpty == true }
    }

    func testLiveOutputGoesWhenTheTurnEnds() async {
        var flushes: [@MainActor () -> Void] = []
        manager.acpLiveFlushScheduler = { flushes.append($0) }
        let agent = ScriptedAgent()
        let s = await readyTab(agent)
        XCTAssertTrue(manager.send(s.id, text: "go"))
        await until("prompt sent") { agent.heldPrompts == 1 }
        output(agent, "running")
        await until("flush scheduled") { flushes.count == 1 }
        flushes.removeFirst()()
        XCTAssertEqual(session(s.id)?.acpLiveOutput, ["t1": "running"])
        agent.endPrompt()
        await until("turn over") { session(s.id)?.status == .idle }
        XCTAssertEqual(session(s.id)?.acpLiveOutput, [:])
    }

    // MARK: - Commission

    func testCommissionACPCreatesTabWithMirrorTranscriptAndACPBackend() async {
        scripted.append(ScriptedAgent())
        let s = manager.commissionACP(agent: sandbox, callsign: "fix-bug")
        let sid = try! XCTUnwrap(s.claudeSessionID)
        XCTAssertEqual(sid, sid.lowercased())
        XCTAssertNotNil(UUID(uuidString: sid))
        XCTAssertEqual(s.backend, .acp(agentName: "Sandbox"))
        XCTAssertEqual(s.transcriptPath, TranscriptMirror.url(base: base, session: sid).path)
        XCTAssertEqual(s.cwd, agentCwd)
        XCTAssertEqual(s.status, .unknown)
        XCTAssertEqual(s.displayTitle, "fix-bug")
        XCTAssertEqual(manager.sessions.map(\.id), [s.id])
        XCTAssertEqual(manager.selectedID, s.id)
        XCTAssertEqual(launchedLogs, [SessionManager.acpLogURL(base: base, session: sid)])
        XCTAssertEqual(SessionManager.acpLogURL(base: base, session: sid),
                       base.appendingPathComponent("acp").appendingPathComponent("\(sid).log"))
        await until("handshake") { session(s.id)?.status == .idle }
        XCTAssertEqual(launched.first?.methods.prefix(2), ["initialize", "session/new"])
        XCTAssertEqual(launched.first?.params(of: "session/new").first?["cwd"]?.stringValue, agentCwd)
    }

    func testATurnsTokensReachTheMirror() async throws {
        let agent = ScriptedAgent()
        let s = await readyTab(agent)
        XCTAssertTrue(manager.send(s.id, text: "hi"))
        await until("prompting") { agent.heldPrompts == 1 }
        let meta = try JSONDecoder().decode(JSONValue.self, from: Data(#"""
        {"quota":{"token_count":{"totalTokens":3,"inputTokens":1,"cachedInputTokens":0,"cachedWriteTokens":0,
        "outputTokens":2}}}
        """#.utf8))
        agent.endPrompt("end_turn", meta: meta)
        await until("idle") { session(s.id)?.status == .idle }
        let sid = try XCTUnwrap(session(s.id)?.claudeSessionID)
        let mirror = TranscriptMirror.url(base: base, session: sid)
        XCTAssertTrue(lines(mirror).contains { $0.contains("\"\(ChatHistory.turnUsageField)\"") })
    }

    /// The session bridge rides on `session/new` only while Admiral's listener runs: then it is
    /// `<mcpCallbackURL>/mcp/session` with the tab's own token as the bearer; otherwise there is
    /// no MCP server, and the tab says why.
    func testSessionBridgeIsOfferedOnlyWhileTheListenerRuns() async throws {
        let http: JSONValue = .object(["mcpCapabilities": .object(["http": .bool(true)])])
        let down = await readyTab(ScriptedAgent(capabilities: http), callsign: "down")
        XCTAssertEqual(launched.last?.params(of: "session/new").first?["mcpServers"]?.arrayValue?.count, 0)
        await until("record") { session(down.id)?.acpCapabilities != nil }
        XCTAssertEqual(session(down.id)?.acpCapabilities?.reason(.bridgeTools),
                       "Admiral's session bridge is not running")

        manager.sessionBridgeRunning = { true }
        let up = await readyTab(ScriptedAgent(capabilities: http), callsign: "up")
        let server = try XCTUnwrap(launched.last?.params(of: "session/new").first?["mcpServers"]?.arrayValue?.first)
        XCTAssertEqual(server["name"]?.stringValue, "admiral")
        XCTAssertEqual(server["url"]?.stringValue, "http://host.docker.internal:4142/mcp/session")
        XCTAssertEqual(server["headers"]?.arrayValue?.first?["value"]?.stringValue, "Bearer \(up.token)")
        await until("record") { session(up.id)?.acpCapabilities != nil }
        XCTAssertNil(session(up.id)?.acpCapabilities?.reason(.bridgeTools))
    }

    func testCommissionACPUsesTheGivenCwdOverTheAgentsDefault() async {
        scripted.append(ScriptedAgent())
        let s = manager.commissionACP(agent: sandbox, callsign: "x", cwd: "/workspace/other")
        XCTAssertEqual(s.cwd, "/workspace/other")
        await until("handshake") { session(s.id)?.status == .idle }
        XCTAssertEqual(launched.first?.params(of: "session/new").first?["cwd"]?.stringValue, "/workspace/other")
        XCTAssertEqual(launchedConfigs.first?.cwd, "/workspace/other")
    }

    func testAgentSessionIDPersistedAfterSessionNew() async {
        scripted.append(ScriptedAgent())
        let s = manager.commissionACP(agent: sandbox, callsign: "fix-bug")
        XCTAssertTrue(manager.restorableSessions().isEmpty, "nothing to restore before the agent named its session")
        await until("record") { !manager.restorableSessions().isEmpty }
        let record = manager.restorableSessions().first
        XCTAssertEqual(record?.acpAgentName, "Sandbox")
        XCTAssertEqual(record?.acpSessionID, "s1")
        XCTAssertEqual(record?.sessionID, s.claudeSessionID, "Admiral state stays keyed by the local id")
        XCTAssertEqual(record?.cwd, agentCwd)
        XCTAssertEqual(session(s.id)?.acpSessionID, "s1")
    }

    func testScratchACPTabIsNotPersisted() async {
        scripted.append(ScriptedAgent())
        let s = manager.commissionACP(agent: sandbox, callsign: "tmp", scratch: true)
        await until("handshake") { session(s.id)?.status == .idle }
        XCTAssertTrue(manager.restorableSessions().isEmpty)
        XCTAssertNil(manager.selectedID)
    }

    func testOldRecordsDecodeWithoutACPFields() throws {
        let json = #"[{"cwd":"/tmp","sessionID":"a","callsign":"c"}]"#
        let records = try JSONDecoder().decode([OpenSessionRecord].self, from: Data(json.utf8))
        XCTAssertNil(records.first?.acpAgentName)
        XCTAssertNil(records.first?.acpSessionID)
    }

    func testSetTeamKeepsTheACPRecord() async {
        let s = await readyTab()
        await until("record") { manager.restorableSessions().first?.acpSessionID == "s1" }
        manager.setTeam(s.id, team: "blue")
        let record = manager.restorableSessions().first
        XCTAssertEqual(record?.teamName, "blue")
        XCTAssertEqual(record?.acpAgentName, "Sandbox")
        XCTAssertEqual(record?.acpSessionID, "s1")
    }

    // MARK: - Status / input

    func testStatusComesFromControllerNotSessionFiles() async throws {
        let agent = ScriptedAgent()
        let s = await readyTab(agent)
        let sid = try XCTUnwrap(s.claudeSessionID)
        // A claude session file claiming the same id is idle: it must not win over the controller.
        let dir = base.appendingPathComponent("sessions")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data(#"{"pid":999,"sessionId":"\#(sid)","status":"idle","updatedAt":1}"#.utf8)
            .write(to: dir.appendingPathComponent("999.json"))
        XCTAssertTrue(manager.inject(s.id, text: "work"))
        await until("busy") { session(s.id)?.status == .busy }
        manager.refreshStatuses()
        XCTAssertEqual(session(s.id)?.status, .busy)
        manager.resolveTranscript(for: s.id)
        XCTAssertEqual(session(s.id)?.transcriptPath, TranscriptMirror.url(base: base, session: sid).path)
        await until("prompt") { agent.heldPrompts == 1 }
        agent.endPrompt()
        await until("idle") { session(s.id)?.status == .idle }
    }

    func testInjectRoutesToSessionPrompt() async throws {
        let agent = ScriptedAgent()
        let s = await readyTab(agent)
        let sid = try XCTUnwrap(s.claudeSessionID)
        XCTAssertTrue(manager.inject(s.id, text: "hello there"))
        await until("prompt") { !agent.prompts().isEmpty }
        XCTAssertEqual(agent.prompts().count, 1)
        XCTAssertTrue(agent.prompts()[0].hasSuffix("hello there"), agent.prompts()[0])
        // The mark went down before the in-process UserPromptSubmit ran, so the chat shows it as Admiral's.
        await until("ledger") {
            ChatLedger.read(base: base, session: sid).contains { $0.kind == .prompt && $0.text == "hello there" }
        }
        let event = ChatLedger.read(base: base, session: sid).first { $0.kind == .prompt }
        XCTAssertEqual(event?.source, "admiral")
    }

    func testSendAndAnswerReportTheDriversResult() async {
        let s = await readyTab()
        XCTAssertTrue(manager.send(s.id, text: "typed"))
        XCTAssertFalse(manager.allowPermission(s.id), "no open permission")
        XCTAssertFalse(manager.send(UUID(), text: "nowhere"))
    }

    // MARK: - @file

    private let lsFilesArgv = ["git", "-c", "core.quotepath=off", "ls-files", "-z", "--cached", "--others",
                               "--exclude-standard"]

    func testACPFilesListsThroughTheRunnerAndCaches() async {
        execRunner = ExecFake(lsFiles: "a\0b\0")
        let s = await readyTab()
        let first = await manager.acpFiles(s.id)
        XCTAssertEqual(first, ["a", "b"])
        let second = await manager.acpFiles(s.id)
        XCTAssertEqual(second, ["a", "b"])
        XCTAssertEqual(execRunner?.calls.filter { $0 == lsFilesArgv }.count, 1, "the second call is cached")
    }

    /// `-z` output is taken verbatim (a `"` stays), and a name holding a control character is dropped.
    func testACPFilesSplitsOnNULAndDropsControlCharacters() async {
        execRunner = ExecFake(lsFiles: "a\"b.txt\0tab\tx.txt\0line\nbreak\0src/c d.swift\0")
        let s = await readyTab()
        let files = await manager.acpFiles(s.id)
        XCTAssertEqual(files, ["a\"b.txt", "src/c d.swift"])
    }

    /// A failed listing is not cached: the next call runs again and can succeed.
    func testACPFilesFailureIsRetried() async {
        let s = await readyTab()
        let failed = await manager.acpFiles(s.id)
        XCTAssertEqual(failed, [])
        execRunner?.lsFiles = "a\0"
        let retried = await manager.acpFiles(s.id)
        XCTAssertEqual(retried, ["a"])
        XCTAssertEqual(execRunner?.calls.filter { $0 == lsFilesArgv }.count, 2)
    }

    func testACPFilesNotARepoIsEmptyAndNoRunnerIsNil() async {
        let s = await readyTab()
        let notRepo = await manager.acpFiles(s.id)
        XCTAssertEqual(notRepo, [])
        execRunner = nil
        let other = await readyTab(callsign: "other")
        let none = await manager.acpFiles(other.id)
        XCTAssertNil(none)
    }

    func testSendACPCarriesMentionsAsLinks() async throws {
        let agent = ScriptedAgent()
        let s = await readyTab(agent)
        XCTAssertTrue(manager.sendACP(s.id, text: "look at @src/a b.swift", mentions: ["src/a b.swift"]))
        await until("prompt") { !agent.prompts().isEmpty }
        XCTAssertTrue(agent.prompts()[0].hasSuffix("look at @src/a b.swift"), agent.prompts()[0])
        let blocks = agent.params(of: "session/prompt").first?["prompt"]?.arrayValue ?? []
        XCTAssertEqual(blocks.last?["uri"]?.stringValue, "file://\(agentCwd)/src/a%20b.swift")
        XCTAssertEqual(blocks.last?["name"]?.stringValue, "src/a b.swift")
        XCTAssertFalse(manager.sendACP(UUID(), text: "nowhere", mentions: []))
    }

    func testFailedHandshakeStrandsNothingSilently() async throws {
        let agent = advertisingAgent()
        sandbox.defaultConfigOptions = ["mode": "bypassPermissions"]
        agent.on("session/set_config_option") { _ in .error(-32603, "root needs IS_SANDBOX=1") }
        scripted.append(agent)
        let s = manager.commissionACP(agent: sandbox, callsign: "x")
        let sid = try XCTUnwrap(s.claudeSessionID)
        // Typed while the handshake is still running: queued, then stranded by the failure.
        XCTAssertTrue(manager.inject(s.id, text: "queued while connecting"))
        await until("dead tab") { session(s.id)?.status == .shell }
        await until("terminated") { agent.fake.terminated }
        let log = lines(SessionManager.acpLogURL(base: base, session: sid)).joined(separator: "\n")
        XCTAssertTrue(log.contains("root needs IS_SANDBOX=1"), log)
        XCTAssertTrue(log.contains("queued while connecting"), log)
        // A refused text leaves no marker behind for a later identical prompt to be mistaken by.
        XCTAssertFalse(manager.inject(s.id, text: "after death"))
        let markers = (try? String(contentsOf: ChatLedger.injectedURL(base: base, session: sid), encoding: .utf8)) ?? ""
        XCTAssertFalse(markers.contains("after death"), markers)
    }

    func testConnectionLogGoesToTheACPLog() async throws {
        let agent = ScriptedAgent()
        let s = await readyTab(agent)
        agent.fake.feed("this is not json")
        let url = SessionManager.acpLogURL(base: base, session: try XCTUnwrap(s.claudeSessionID))
        await until("log line") { lines(url).contains { $0.contains("this is not json") } }
    }

    func testInjectToIdleCompletesATabRun() async throws {
        let agent = ScriptedAgent()
        let s = await readyTab(agent)
        let path = try XCTUnwrap(s.transcriptPath)
        let run = TabRun(backend: manager, config: TabRun.Config(busySeenTimeout: 30, turnTimeout: 5,
                                                                 pollInterval: 0.01))
        XCTAssertTrue(manager.inject(s.id, text: "go"))
        await until("prompt") { agent.heldPrompts == 1 }
        Task {
            try? await Task.sleep(nanoseconds: 150_000_000)
            agent.say("all done")
            agent.endPrompt()
        }
        let turn = await run.awaitTurn(tabID: s.id, path: path, fromOffset: 0)
        XCTAssertFalse(turn.timedOut)
        XCTAssertTrue(turn.text.contains("all done"), turn.text)

        // A prompt that ends in a request error emits no turnEnded: idle alone ends the run.
        let offset = (try? Data(contentsOf: URL(fileURLWithPath: path)).count) ?? 0
        XCTAssertTrue(manager.inject(s.id, text: "again"))
        await until("second prompt") { agent.heldPrompts == 1 }
        Task {
            try? await Task.sleep(nanoseconds: 150_000_000)
            agent.failPrompt(message: "overloaded")
        }
        let failed = await run.awaitTurn(tabID: s.id, path: path, fromOffset: offset)
        XCTAssertFalse(failed.timedOut)
        XCTAssertEqual(session(s.id)?.status, .idle)
    }

    func testTransportEndingMidPromptEndsTheTabRunAsAFailure() async throws {
        let agent = ScriptedAgent()
        let s = await readyTab(agent)
        let path = try XCTUnwrap(s.transcriptPath)
        let run = TabRun(backend: manager, config: TabRun.Config(busySeenTimeout: 30, turnTimeout: 30,
                                                                 pollInterval: 0.01))
        XCTAssertTrue(manager.inject(s.id, text: "go"))
        await until("prompt") { agent.heldPrompts == 1 }
        Task {
            try? await Task.sleep(nanoseconds: 100_000_000)
            agent.fake.finish()   // the container stopped mid-turn
        }
        let started = Date()
        let turn = await run.awaitTurn(tabID: s.id, path: path, fromOffset: 0)
        XCTAssertTrue(turn.agentExited)
        XCTAssertFalse(turn.timedOut)
        XCTAssertLessThan(Date().timeIntervalSince(started), 5, "returned on exit, not at turnTimeout")
        XCTAssertEqual(session(s.id)?.status, .shell)
        XCTAssertEqual(session(s.id)?.connectError, "the agent exited")
    }

    func testAgentDyingBeforeInitializeShowsAReasonAndReloadRecovers() async throws {
        let s = await readyTab(ScriptedAgent(capabilities: resume))
        let sid = try XCTUnwrap(s.claudeSessionID)
        await until("record") { manager.restorableSessions().first?.acpSessionID == "s1" }

        // The container is stopped: docker prints why on stderr and exits before `initialize` answers.
        let dead = ScriptedAgent(capabilities: resume)
        let log = SessionManager.acpLogURL(base: base, session: sid)
        dead.on("initialize") { [dead] _ in
            AcpLog.append("Error response from daemon: container c is not running", to: log)
            dead.fake.finish()
            return .hold
        }
        scripted.append(dead)
        let failed = try XCTUnwrap(manager.reload(s.id))
        await until("dead tab") { session(failed.id)?.status == .shell }
        await until("reason") { session(failed.id)?.connectError != nil }
        XCTAssertEqual(session(failed.id)?.connectError,
                       AcpSessionController.exitedBeforeStart
                           + ": Error response from daemon: container c is not running")
        XCTAssertEqual(manager.restorableSessions().first?.acpSessionID, "s1", "the tab stays restorable")
        XCTAssertEqual(manager.restorableSessions().first?.sessionID, sid)

        scripted.append(ScriptedAgent(capabilities: resume))
        let back = try XCTUnwrap(manager.reload(failed.id))
        await until("recovered") { session(back.id)?.status == .idle }
        XCTAssertNil(session(back.id)?.connectError)
        XCTAssertEqual(back.claudeSessionID, sid)
        XCTAssertEqual(launched.last?.params(of: "session/resume").first?["sessionId"]?.stringValue, "s1")
    }

    func testSessionStartSavesTheCatalogAndShowsTheOptionsOnTheTab() async {
        let store = AcpOptionCatalogStore(defaults: defaults)
        manager.acpOptionCatalog = store
        let s = await readyTab(advertisingAgent())
        XCTAssertEqual(store.load(agentID: sandbox.id).map(\.id), ["mode", "model"])
        XCTAssertEqual(session(s.id)?.acpConfigOptions.map(\.currentValue), ["default", "claude-sonnet-4-6"])

        let error = await manager.setACPConfigOption(s.id, id: "model", value: "claude-opus-4-6")
        XCTAssertNil(error)
        XCTAssertEqual(session(s.id)?.acpConfigOptions.last?.currentValue, "claude-opus-4-6")
        XCTAssertEqual(launched.last?.params(of: "session/set_config_option").last?["configId"]?.stringValue, "model")
    }

    func testSessionStartWithoutOptionsKeepsTheSavedCatalog() async {
        let store = AcpOptionCatalogStore(defaults: defaults)
        manager.acpOptionCatalog = store
        _ = await readyTab(advertisingAgent())
        let saved = store.load(agentID: sandbox.id)
        XCTAssertFalse(saved.isEmpty)
        let bare = ScriptedAgent()
        bare.on("session/new") { _ in .result(.object(["sessionId": .string("s9")])) }
        _ = await readyTab(bare)
        XCTAssertEqual(store.load(agentID: sandbox.id), saved, "an answer with no options never wipes the catalog")
    }

    func testRefusedPickIsTheOptionNameAndTheAgentsMessage() async {
        let agent = advertisingAgent()
        agent.on("session/set_config_option") { _ in .error(-32602, "unknown model") }
        let s = await readyTab(agent)
        let error = await manager.setACPConfigOption(s.id, id: "model", value: "nope")
        XCTAssertEqual(error, "Could not set Model: unknown model")
    }

    func testRefusedStartingOptionIsTheRecordedReason() async {
        let agent = advertisingAgent()
        sandbox.defaultConfigOptions = ["mode": "bypassPermissions"]
        agent.on("session/set_config_option") { _ in .error(-32603, "root needs IS_SANDBOX=1") }
        scripted.append(agent)
        let s = manager.commissionACP(agent: sandbox, callsign: "x")
        await until("reason") { session(s.id)?.connectError != nil }
        XCTAssertEqual(session(s.id)?.connectError, "agent refused mode=bypassPermissions: root needs IS_SANDBOX=1")
    }

    // MARK: - Runner factory

    /// The default factory (not the fake): on this Mac git runs directly, bounded like an exec;
    /// elsewhere with no exec there is no runner at all.
    func testDefaultRunnerFactoryFollowsTheWorkspace() throws {
        let fresh = SessionManager(
            host: FakeTerminalHost(), claudeHome: base, executablePath: "/bin/echo",
            appearanceStore: SessionAppearanceStore(defaults: defaults),
            openSessionsStore: OpenSessionsStore(defaults: defaults), supportDir: base,
            touchedReposStore: TouchedReposStore(defaults: defaults))
        let mac = AcpAgentConfig(name: "m", launch: AcpCommand(command: "npx"), env: ["PATH": "/opt/x"], cwd: "/p")
        let local = try XCTUnwrap(fresh.acpRunnerFactory(mac) as? LocalCommandRunner)
        XCTAssertEqual(local.defaultTimeout, 5)
        XCTAssertEqual(local.environment?["PATH"], "/opt/x", "the agent's own PATH wins, as for its launch")
        var none = mac
        none.workspace = .elsewhere(exec: nil)
        XCTAssertNil(fresh.acpRunnerFactory(none))
        var exec = mac
        exec.workspace = .elsewhere(exec: AcpCommand(command: "ssh", args: ["h"]))
        let remote = try XCTUnwrap(fresh.acpRunnerFactory(exec) as? ExecCommandRunner)
        XCTAssertEqual(remote.exec, AcpCommand(command: "ssh", args: ["h"]))
        fresh.terminateAll()
    }

    // MARK: - Restore / reload

    func testRestoreKeepsACPRecordWhoseCwdIsNotOnTheMac() async {
        XCTAssertFalse(FileManager.default.fileExists(atPath: agentCwd))
        let local = UUID().uuidString.lowercased()
        let record = OpenSessionRecord(cwd: agentCwd, sessionID: local, callsign: "fix-bug",
                                       acpAgentName: "sandbox", acpSessionID: "acp-9")
        guard case let .acp(agent, acpID) = manager.restorePlan(for: record) else {
            return XCTFail("ACP record not restored: \(manager.restorePlan(for: record))")
        }
        XCTAssertEqual(agent.name, "Sandbox")
        XCTAssertEqual(acpID, "acp-9")
        scripted.append(ScriptedAgent(capabilities: resume))
        let s = manager.restoreACP(record, agent: agent, acpSessionID: acpID)
        XCTAssertEqual(s.claudeSessionID, local)
        XCTAssertEqual(s.cwd, agentCwd)
        await until("restored") { session(s.id)?.status == .idle }
        XCTAssertEqual(launched.first?.params(of: "session/resume").first?["sessionId"]?.stringValue, "acp-9")
        XCTAssertFalse(launched.first?.methods.contains("session/new") ?? true)
    }

    func testRestorePlanSkipsUnknownAgentAndMissingFolder() {
        let unknown = OpenSessionRecord(cwd: agentCwd, sessionID: "a", callsign: "c",
                                        acpAgentName: "Gone", acpSessionID: "x")
        guard case let .skip(reason) = manager.restorePlan(for: unknown) else { return XCTFail("not skipped") }
        XCTAssertTrue(reason.contains("Gone"), reason)
        let pty = OpenSessionRecord(cwd: agentCwd, sessionID: "b", callsign: "c")
        guard case .skip = manager.restorePlan(for: pty) else { return XCTFail("PTY record with no folder kept") }
        let here = OpenSessionRecord(cwd: base.path, sessionID: "c", callsign: "c")
        XCTAssertEqual(manager.restorePlan(for: here), .pty(resume: false))
    }

    func testRestoreViaLoadDoesNotDuplicateTheMirror() async throws {
        let local = UUID().uuidString.lowercased()
        let mirror = TranscriptMirror.url(base: base, session: local)
        try FileManager.default.createDirectory(
            at: mirror.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("{\"type\":\"user\"}\n{\"type\":\"assistant\"}\n".utf8).write(to: mirror)
        let agent = ScriptedAgent(capabilities: .object(["loadSession": .bool(true)]))
        agent.on("session/load") { [agent] p in
            agent.say("old reply", session: p["sessionId"]?.stringValue ?? "")
            return .result(.null)
        }
        scripted.append(agent)
        let record = OpenSessionRecord(cwd: agentCwd, sessionID: local, callsign: "c",
                                       acpAgentName: "Sandbox", acpSessionID: "acp-1")
        let s = manager.restoreACP(record, agent: sandbox, acpSessionID: "acp-1")
        await until("restored") { session(s.id)?.status == .idle }
        XCTAssertTrue(manager.inject(s.id, text: "next"))
        await until("live prompt mirrored") { lines(mirror).count == 3 }
        XCTAssertFalse(lines(mirror).contains { $0.contains("old reply") }, "replay duplicated into the mirror")
    }

    func testRestoreViaLoadRebuildsAMissingMirror() async throws {
        let local = UUID().uuidString.lowercased()
        let mirror = TranscriptMirror.url(base: base, session: local)
        let agent = ScriptedAgent(capabilities: .object(["loadSession": .bool(true)]))
        agent.on("session/load") { [agent] p in
            agent.say("old reply", session: p["sessionId"]?.stringValue ?? "")
            return .result(.null)
        }
        scripted.append(agent)
        let record = OpenSessionRecord(cwd: agentCwd, sessionID: local, callsign: "c",
                                       acpAgentName: "Sandbox", acpSessionID: "acp-1")
        let s = manager.restoreACP(record, agent: sandbox, acpSessionID: "acp-1")
        await until("restored") { session(s.id)?.status == .idle }
        await until("replay mirrored") { lines(mirror).contains { $0.contains("old reply") } }
    }

    func testReloadRestoresTheSameLocalSession() async throws {
        let first = ScriptedAgent(capabilities: resume)
        let s = await readyTab(first)
        await until("record") { manager.restorableSessions().first?.acpSessionID == "s1" }
        scripted.append(ScriptedAgent(capabilities: resume))
        let fresh = try XCTUnwrap(manager.reload(s.id))
        XCTAssertEqual(fresh.claudeSessionID, s.claudeSessionID)
        XCTAssertEqual(fresh.backend, .acp(agentName: "Sandbox"))
        await until("old terminated") { first.fake.terminated }
        await until("reloaded") { session(fresh.id)?.status == .idle }
        XCTAssertEqual(launched.last?.params(of: "session/resume").first?["sessionId"]?.stringValue, "s1")
        XCTAssertEqual(manager.sessions.count, 1)
    }

    // MARK: - Fork / delete / import

    func testForkUsesSessionForkWhenAdvertised() async throws {
        let other = await readyTab(callsign: "other")
        let source = await readyTab(ScriptedAgent(capabilities: fork), callsign: "src")
        manager.move(source.id, before: other.id)
        scripted.append(ScriptedAgent(capabilities: fork))
        manager.fork(source.id)
        XCTAssertEqual(manager.sessions.count, 3)
        let forked = manager.sessions[1]
        XCTAssertEqual(manager.sessions.map(\.id), [source.id, forked.id, other.id])
        XCTAssertEqual(forked.displayTitle, "src-(fork)")
        XCTAssertEqual(forked.backend, .acp(agentName: "Sandbox"))
        XCTAssertNotEqual(forked.claudeSessionID, source.claudeSessionID)
        XCTAssertEqual(manager.selectedID, forked.id)
        await until("forked") { session(forked.id)?.acpSessionID == "s2" }
        XCTAssertEqual(launched.last?.params(of: "session/fork").first?["sessionId"]?.stringValue, "s1")
    }

    func testForkNoOpWithoutCapability() async {
        let source = await readyTab()
        manager.fork(source.id)
        XCTAssertEqual(manager.sessions.count, 1)
        XCTAssertEqual(launched.count, 1)
    }

    func testDeleteClosesAndTerminates() async {
        let agent = ScriptedAgent(capabilities: close)
        let s = await readyTab(agent)
        await until("record") { !manager.restorableSessions().isEmpty }
        manager.delete(s.id)
        await until("terminated") { agent.fake.terminated }
        XCTAssertTrue(agent.methods.contains("session/close"))
        XCTAssertEqual(agent.params(of: "session/close").first?["sessionId"]?.stringValue, "s1")
        XCTAssertTrue(manager.restorableSessions().isEmpty)
        XCTAssertTrue(manager.sessions.isEmpty)
    }

    func testImportListsSessionsAndSkipsAlreadyOpen() async {
        let open = ScriptedAgent()
        open.on("session/new") { _ in .result(.object(["sessionId": .string("a1")])) }
        _ = await readyTab(open)
        let lister = ScriptedAgent(capabilities: list)
        lister.on("session/list") { _ in
            .result(.object(["sessions": .array([
                .object(["sessionId": .string("a1"), "cwd": .string("/w"), "title": .string("One")]),
                .object(["sessionId": .string("a2"), "cwd": .string("/w"), "title": .string("Two")]),
            ])]))
        }
        scripted.append(lister)
        let found = await manager.importACPSessions(agent: sandbox)
        XCTAssertEqual(found.map(\.acpSessionID), ["a2"])
        XCTAssertEqual(found.map(\.title), ["Two"])
        XCTAssertEqual(lister.methods, ["initialize", "session/list"], "never session/new as a probe")
        XCTAssertEqual(lister.params(of: "session/list").first?["cwd"]?.stringValue, agentCwd)
        XCTAssertTrue(lister.fake.terminated)
        XCTAssertEqual(manager.sessions.count, 1, "import only lists; it opens nothing")
    }

    func testImportWithoutListCapabilityAsksNothing() async {
        let lister = ScriptedAgent()
        scripted.append(lister)
        let found = await manager.importACPSessions(agent: sandbox)
        XCTAssertTrue(found.isEmpty)
        XCTAssertEqual(lister.methods, ["initialize"])
        XCTAssertTrue(lister.fake.terminated)
    }

    // MARK: - Capability record / git through exec

    func testCapabilityRecordNegotiatedThenProbedThroughExec() async {
        execRunner = ExecFake(ghAuthed: false)
        let s = await readyTab(ScriptedAgent(capabilities: fork))
        await until("probes") { session(s.id)?.acpCapabilities?.git != nil }
        let record = session(s.id)?.acpCapabilities
        XCTAssertEqual(record?.negotiated.fork, true)
        XCTAssertEqual(record?.hasExec, true)
        XCTAssertEqual(record?.git, true)
        XCTAssertEqual(record?.gh, true)
        XCTAssertEqual(record?.ghAuthed, false)
        XCTAssertEqual(record?.isEnabled(.branch), true)
        XCTAssertEqual(record?.reason(.prWatch), "gh is not logged in in the agent's environment")
    }

    func testBranchRefreshRunsThroughTheTabsExecRunner() async {
        let s = await readyTab()
        await until("probes") { session(s.id)?.acpCapabilities?.git == true }
        XCTAssertEqual(manager.gitAccess(for: try! XCTUnwrap(session(s.id)))?.interval, 5)
        manager.refreshGitBranch(for: s.id)
        await until("branch") { session(s.id)?.gitBranch == "feature-x" }
        XCTAssertTrue(execRunner?.calls.contains(["git", "-C", agentCwd, "symbolic-ref", "--short", "HEAD"]) ?? false)
    }

    func testNoExecLeavesRecordUnprobedAndBranchAlone() async {
        execRunner = nil
        let s = await readyTab()
        await until("record") { session(s.id)?.acpCapabilities != nil }
        let record = session(s.id)?.acpCapabilities
        XCTAssertNil(record?.git)
        XCTAssertEqual(record?.hasExec, false)
        XCTAssertEqual(record?.reason(.branch), "No exec command configured for this agent")
        XCTAssertNil(manager.gitAccess(for: try! XCTUnwrap(session(s.id))))
        manager.refreshGitBranch(for: s.id)
        try? await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertNil(session(s.id)?.gitBranch, "the Mac's git must never answer for the agent's cwd")
    }

    func testPtyTabKeepsLocalGitOnTheTwoSecondThrottle() {
        let s = AgentSession(callsign: "x", cwd: "/tmp")
        XCTAssertEqual(manager.gitAccess(for: s)?.interval, 2)
        XCTAssertTrue(manager.gitAccess(for: s)?.runner is LocalCommandRunner)
    }

    // MARK: - Permission / elicitation into the chat, queue, test connection, import

    private let permissionParams: JSONValue = .object([
        "sessionId": .string("s1"),
        "toolCall": .object(["title": .string("Run rm -rf build")]),
        "options": .array([
            .object(["optionId": .string("once"), "kind": .string("allow_once"), "name": .string("Allow")]),
            .object(["optionId": .string("no"), "kind": .string("reject_once"), "name": .string("Reject")]),
        ]),
    ])

    private func chatItems(_ s: AgentSession) -> [ChatItem] {
        ChatHistory.live(base: base, session: s.claudeSessionID ?? "", transcriptPath: s.transcriptPath).items
    }

    /// A permission request becomes the PTY tab's permission card (a `.needs` ledger event)
    /// and a "needs you" notification; it is never answered on its own, and Allow closes it.
    func testPermissionRequestShowsTheCardNotifiesAndAllowClosesIt() async throws {
        var posted: [(NotificationKind, String, String)] = []
        manager.postNotification = { _, kind, title, body in posted.append((kind, title, body)) }
        let agent = ScriptedAgent()
        let s = await readyTab(agent)
        XCTAssertTrue(manager.send(s.id, text: "go"))
        await until("prompt sent") { agent.heldPrompts == 1 }
        agent.ask(id: "p1", method: "session/request_permission", params: permissionParams)
        await until("card") { chatItems(s).contains { if case .needs(_, _, _, true) = $0 { true } else { false } } }
        guard case let .needs(_, text, _, _)? = chatItems(s).last else { return XCTFail("no needs card") }
        XCTAssertEqual(text, "Run rm -rf build")
        XCTAssertEqual(posted.map(\.0), [.needsInput])
        XCTAssertEqual(posted.first?.1, "@fix-bug needs you")
        XCTAssertEqual(posted.first?.2, "Run rm -rf build")
        XCTAssertNil(agent.reply(to: "p1"), "never auto-approved")

        XCTAssertTrue(manager.allowPermission(s.id))
        await until("allowed") { agent.reply(to: "p1") != nil }
        XCTAssertEqual(agent.reply(to: "p1")?["result"]?["outcome"]?["optionId"]?.stringValue, "once")
        await until("card closed") {
            !chatItems(s).contains { if case .needs(_, _, _, true) = $0 { true } else { false } }
        }
    }

    /// `end_turn` is the ACP moment of claude's `idle_prompt`: the same "needs you" note, through
    /// the one gate (which suppresses it for the tab being viewed). Other stop reasons say nothing.
    func testEndTurnPostsTheNeedsYouNotificationAndCancelDoesNot() async {
        var posted: [(UUID, NotificationKind, String, String)] = []
        manager.postNotification = { id, kind, title, body in posted.append((id, kind, title, body)) }
        let agent = ScriptedAgent()
        let s = await readyTab(agent)
        XCTAssertTrue(manager.send(s.id, text: "go"))
        await until("prompt sent") { agent.heldPrompts == 1 }
        agent.endPrompt()
        await until("idle") { session(s.id)?.status == .idle && posted.count == 1 }
        XCTAssertEqual(posted.first?.0, s.id)
        XCTAssertEqual(posted.first?.1, .needsInput)
        XCTAssertEqual(posted.first?.2, "@fix-bug needs you")
        XCTAssertEqual(posted.first?.3, "The agent is waiting for you")

        XCTAssertTrue(manager.send(s.id, text: "again"))
        await until("second prompt") { agent.heldPrompts == 1 }
        agent.endPrompt("cancelled")
        await until("idle again") { session(s.id)?.status == .idle }
        try? await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(posted.count, 1, "a cancelled turn is the user's own doing — no note")
    }

    /// An `end_turn` that the tab immediately continues (a queued message) is not the agent waiting
    /// on the user: the note comes only once the queue has drained and the tab is idle.
    func testNeedsYouWaitsForTheQueueToDrain() async {
        var posted = 0
        manager.postNotification = { _, _, _, _ in posted += 1 }
        let agent = ScriptedAgent()
        let s = await readyTab(agent)
        XCTAssertTrue(manager.send(s.id, text: "one"))
        await until("first prompt") { agent.heldPrompts == 1 }
        XCTAssertTrue(manager.send(s.id, text: "two"))
        agent.endPrompt()
        await until("queued prompt sent") { agent.prompts().count == 2 }
        try? await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(posted, 0, "the queue continues the turn")
        agent.endPrompt()
        await until("idle") { session(s.id)?.status == .idle && posted == 1 }
        try? await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(posted, 1)
    }

    /// An ACP tab takes a prompt for certain — queued until the handshake is done counts. So a
    /// TabRun delivering into a tab still `.unknown` past its wait sends the prompt ONCE: no
    /// "did the transcript gain it?" check, and no retry queueing copies behind it.
    func testTabRunDeliversOnceIntoAnACPTabStillConnecting() async throws {
        let agent = ScriptedAgent()
        agent.on("initialize") { _ in .hold }
        scripted.append(agent)
        let s = manager.commissionACP(agent: sandbox, callsign: "slow")
        let run = TabRun(backend: manager, config: TabRun.Config(
            pollInterval: 0.01, injectReadyTimeout: 0.05, injectVerifyTimeout: 0.05, injectMaxAttempts: 3))
        let path = try XCTUnwrap(manager.transcriptPath(tabID: s.id))
        let landed = await run.deliver("do the thing", tabID: s.id, path: path, baselineUserCount: 0)
        XCTAssertTrue(landed)
        XCTAssertEqual(session(s.id)?.status, .unknown)
        XCTAssertEqual(session(s.id)?.acpQueued, ["do the thing"])
    }

    /// A Stop block's follow-up (here the goal review) goes out as the next prompt, but Admiral
    /// wrote it: Chat shows it as Admiral's, not the user's — while the user's own prompt stays theirs.
    func testAStopFollowUpShowsInChatAsAdmirals() async throws {
        let agent = ScriptedAgent()
        let s = await readyTab(agent)
        let sid = try XCTUnwrap(s.claudeSessionID)
        guard case let .success(goals) = SessionGoals.make(from: ["ship it"]) else { return XCTFail("fixture") }
        GoalsStore(base: base).set(goals, forSession: sid)
        XCTAssertTrue(manager.send(s.id, text: "go"))
        await until("prompt sent") { agent.heldPrompts == 1 }
        agent.endPrompt()
        await until("follow-up sent") { agent.prompts().count == 2 && agent.heldPrompts == 1 }
        let followUp = try XCTUnwrap(agent.prompts().last)
        let prompts = chatItems(s).compactMap { item -> (String, String?)? in
            if case let .prompt(_, text, source, _) = item { return (text, source) }
            return nil
        }
        XCTAssertEqual(prompts.map(\.0), ["go", followUp])
        XCTAssertEqual(prompts.map(\.1), [nil, "admiral"])
    }

    /// Deny is the card's interrupt: the request is cancelled and the card closes.
    func testDenyCancelsThePermissionAndClosesTheCard() async {
        let agent = ScriptedAgent()
        let s = await readyTab(agent)
        XCTAssertTrue(manager.send(s.id, text: "go"))
        await until("prompt sent") { agent.heldPrompts == 1 }
        agent.ask(id: "p1", method: "session/request_permission", params: permissionParams)
        await until("card") { ChatHistory.live(base: base, session: s.claudeSessionID!, transcriptPath: nil).isWaiting }
        manager.interrupt(s.id)
        await until("cancelled") { agent.reply(to: "p1") != nil }
        XCTAssertEqual(agent.reply(to: "p1")?["result"]?["outcome"]?["outcome"]?.stringValue, "cancelled")
        await until("card closed") {
            !ChatHistory.live(base: base, session: s.claudeSessionID!, transcriptPath: nil).isWaiting
        }
    }

    /// An elicitation is the AskUserQuestion card; its answers go back as the elicitation's
    /// response — not typed in as a prompt — and the card closes.
    func testElicitationShowsTheQuestionCardAndIsAnsweredAsTheResponse() async throws {
        var posted: [NotificationKind] = []
        manager.postNotification = { _, kind, _, _ in posted.append(kind) }
        let agent = ScriptedAgent()
        let s = await readyTab(agent)
        XCTAssertTrue(manager.send(s.id, text: "go"))
        await until("prompt sent") { agent.heldPrompts == 1 }
        agent.ask(id: "e1", method: "elicitation/create", params: .object([
            "sessionId": .string("s1"), "mode": .string("form"), "message": .string("Pick a database"),
            "requestedSchema": .object(["type": .string("object"), "properties": .object([
                "db": .object(["type": .string("string"), "title": .string("DB"),
                               "enum": .array([.string("pg"), .string("my")])]),
            ])]),
        ]))
        let sid = try XCTUnwrap(s.claudeSessionID)
        await until("card") { ChatHistory.live(base: base, session: sid, transcriptPath: nil).openAsk != nil }
        let questions = try XCTUnwrap(
            ChatHistory.live(base: base, session: sid, transcriptPath: nil).openAsk?.questions)
        XCTAssertEqual(questions.first?.header, "DB")
        XCTAssertEqual(posted, [.question])

        XCTAssertTrue(manager.answerAsk(s.id, questions: questions, answers: ["pg"]))
        await until("answered") { agent.reply(to: "e1") != nil }
        XCTAssertEqual(agent.reply(to: "e1")?["result"]?["action"]?.stringValue, "accept")
        XCTAssertEqual(agent.reply(to: "e1")?["result"]?["content"]?["db"]?.stringValue, "pg")
        XCTAssertEqual(agent.prompts().count, 1, "the answer is not a typed prompt")
        await until("card closed") { ChatHistory.live(base: base, session: sid, transcriptPath: nil).openAsk == nil }
    }

    /// The bridge's AskUserQuestion mirror writes a card but holds no elicitation: the answers
    /// must go to the agent as the next prompt, exactly as a PTY tab types them.
    func testBridgeAskAnswerWithNoElicitationIsSentAsAPrompt() async throws {
        let agent = ScriptedAgent()
        let s = await readyTab(agent)
        let questions = [AskQuestion(question: "Which database?", header: "DB", options: [])]
        XCTAssertTrue(manager.answerAsk(s.id, questions: questions, answers: ["pg"]))
        await until("prompt") { agent.prompts().count == 1 }
        XCTAssertEqual(agent.prompts().count, 1)
        XCTAssertTrue(
            agent.prompts()[0].hasSuffix(AskAnswer.text(questions: questions, answers: ["pg"])), agent.prompts()[0])
    }

    private func noteForm(_ title: String) -> JSONValue {
        .object(["sessionId": .string("s1"), "mode": .string("form"), "message": .string(title),
                 "requestedSchema": .object(["type": .string("object"), "properties": .object([
                     "note": .object(["type": .string("string"), "title": .string(title)]),
                 ])])])
    }

    /// Answering surfaces the agent's next question at once; the answers must land on the card
    /// they answer, never close the next one.
    func testAnsweringOneElicitationLeavesTheNextOpen() async throws {
        let agent = ScriptedAgent()
        let s = await readyTab(agent)
        XCTAssertTrue(manager.send(s.id, text: "go"))
        await until("prompt sent") { agent.heldPrompts == 1 }
        agent.ask(id: "e1", method: "elicitation/create", params: noteForm("First"))
        agent.ask(id: "e2", method: "elicitation/create", params: noteForm("Second"))
        let sid = try XCTUnwrap(s.claudeSessionID)
        func live() -> ChatTranscript { ChatHistory.live(base: base, session: sid, transcriptPath: nil) }
        await until("first card") { live().openAsk?.questions.first?.header == "First" }
        let first = try XCTUnwrap(live().openAsk?.questions)
        XCTAssertTrue(manager.answerAsk(s.id, questions: first, answers: ["a note"]))
        await until("second card") { live().openAsk?.questions.first?.header == "Second" }
        let asks = live().items.compactMap { item -> String? in
            guard case let .ask(_, q, _, open, answers) = item else { return nil }
            return "\(q.first?.header ?? ""):\(open):\(answers ?? [])"
        }
        XCTAssertEqual(asks, ["First:false:[\"a note\"]", "Second:true:[]"])
    }

    func testCancelAskRepliesCancelAndClosesTheCard() async throws {
        let agent = ScriptedAgent()
        let s = await readyTab(agent)
        XCTAssertTrue(manager.send(s.id, text: "go"))
        await until("prompt sent") { agent.heldPrompts == 1 }
        agent.ask(id: "e1", method: "elicitation/create", params: noteForm("First"))
        let sid = try XCTUnwrap(s.claudeSessionID)
        await until("card") { ChatHistory.live(base: base, session: sid, transcriptPath: nil).openAsk != nil }
        manager.cancelAsk(s.id)
        await until("replied") { agent.reply(to: "e1") != nil }
        XCTAssertEqual(agent.reply(to: "e1")?["result"]?["action"]?.stringValue, "cancel")
        await until("closed") { ChatHistory.live(base: base, session: sid, transcriptPath: nil).openAsk == nil }
        XCTAssertEqual(agent.prompts().count, 1, "nothing typed")
    }

    func testQueuedInputShowsOnTheTab() async {
        let agent = ScriptedAgent()
        let s = await readyTab(agent)
        XCTAssertTrue(manager.send(s.id, text: "first"))
        await until("prompt sent") { agent.heldPrompts == 1 }
        XCTAssertTrue(manager.send(s.id, text: "second"))
        await until("queued") { session(s.id)?.acpQueued == ["second"] }
        agent.endPrompt()
        await until("drained") { session(s.id)?.acpQueued == [] }
    }

    /// Test connection: initialize only — never session/new — then the agent is ended; the
    /// result is the record a tab would start with, exec probes included.
    func testConnectionTestInitializesOnlyAndProbes() async throws {
        let agent = ScriptedAgent(capabilities: fork)
        agent.on("initialize") { _ in
            .result(.object([
                "agentCapabilities": self.fork,
                "agentInfo": .object(["name": .string("claude-agent-acp"), "version": .string("0.100.0")]),
            ]))
        }
        scripted.append(agent)
        let result = await manager.testACPConnection(sandbox)
        guard case let .connected(record) = result else { return XCTFail("expected connected, got \(result)") }
        XCTAssertEqual(record.negotiated.agentName, "claude-agent-acp")
        XCTAssertEqual(record.negotiated.agentVersion, "0.100.0")
        XCTAssertTrue(record.isEnabled(.fork))
        XCTAssertEqual(record.git, true)
        XCTAssertEqual(record.ghAuthed, true)
        XCTAssertEqual(agent.methods, ["initialize"], "never session/new as a health check")
        XCTAssertTrue(agent.fake.terminated)
        XCTAssertTrue(manager.sessions.isEmpty, "a test opens no tab")
    }

    func testConnectionTestFailureCarriesTheAgentsStderr() async throws {
        let dead = ScriptedAgent()
        let log = SessionManager.acpLogURL(base: base, session: "test-\(sandbox.id.uuidString.lowercased())")
        dead.on("initialize") { [dead] _ in
            AcpLog.append("Error response from daemon: container c is not running", to: log)
            dead.fake.finish()
            return .hold
        }
        scripted.append(dead)
        let result = await manager.testACPConnection(sandbox)
        XCTAssertEqual(result, .failed(
            message: "the agent exited or did not answer initialize: "
                + "Error response from daemon: container c is not running",
            log: log))
    }

    /// A real launch of a command that is on no PATH: the message carries env's own words and
    /// the hint to give the full path.
    func testConnectionTestOfAMissingCommandSaysWhyAndHowToFixIt() async throws {
        manager.acpTransportFactory = {
            try ProcessAcpTransport(command: $0.launch, env: $0.env, logURL: $1, loginPath: { nil })
        }
        let missing = AcpAgentConfig(name: "Gone", launch: AcpCommand(command: "no-such-acp-agent"), cwd: agentCwd)
        let result = await manager.testACPConnection(missing)
        guard case let .failed(message, _) = result else { return XCTFail("expected failed, got \(result)") }
        XCTAssertEqual(message, "the agent exited or did not answer initialize: "
            + "env: no-such-acp-agent: No such file or directory"
            + " \u{2014} is `no-such-acp-agent` on your PATH?"
            + " Use its full path (e.g. /usr/local/bin/no-such-acp-agent)")
    }

    /// `docker exec` writes an OCI failure to STDOUT, then exits 127 — that line is the reason,
    /// and since it is not env's own complaint, no Mac-PATH hint.
    func testConnectionTestFailureCarriesANonJSONStdoutLine() async throws {
        let dir = try ToolDir(name: "fake-docker", script: """
            echo 'OCI runtime exec failed: exec: "claude-agent-acp": executable file not found in $PATH'
            exit 127
            """)
        defer { dir.remove() }
        manager.acpTransportFactory = {
            try ProcessAcpTransport(command: $0.launch, env: $0.env, logURL: $1, loginPath: { dir.url.path })
        }
        let box = AcpAgentConfig(name: "Box", launch: AcpCommand(command: "fake-docker"), cwd: agentCwd)
        let result = await manager.testACPConnection(box)
        guard case let .failed(message, _) = result else { return XCTFail("expected failed, got \(result)") }
        XCTAssertEqual(message, "the agent exited or did not answer initialize: "
            + #"OCI runtime exec failed: exec: "claude-agent-acp": executable file not found in $PATH"#)
    }

    func testOpeningAnImportedSessionTwiceSelectsTheOpenTab() async {
        scripted.append(ScriptedAgent(capabilities: resume))
        let first = manager.openImportedACP(agent: sandbox, acpSessionID: "a7", title: "Fix the login bug")
        XCTAssertEqual(first.displayTitle, "Fix-the-login-bug")
        await until("restored") { session(first.id)?.status == .idle }
        XCTAssertEqual(launched.last?.params(of: "session/resume").first?["sessionId"]?.stringValue, "a7")
        let other = await readyTab(callsign: "other")
        XCTAssertEqual(manager.selectedID, other.id)
        let again = manager.openImportedACP(agent: sandbox, acpSessionID: "a7", title: "Fix the login bug")
        XCTAssertEqual(again.id, first.id)
        XCTAssertEqual(manager.selectedID, first.id)
        XCTAssertEqual(manager.sessions.count, 2)
    }

    /// The fork gate reads the tab's record — the same source as the menu item.
    func testForkGateReadsTheCapabilityRecord() async {
        let source = await readyTab(ScriptedAgent(capabilities: fork))
        manager.update(source.id) { $0.acpCapabilities?.negotiated.fork = false }
        manager.fork(source.id)
        XCTAssertEqual(manager.sessions.count, 1, "the record says no fork")
    }

    // MARK: - Background work

    /// An `Agent` call opening (no status) or reaching `status`, as claude-agent-acp sends it.
    /// Nonisolated: a scripted handler (`session/load`) builds one off the main actor.
    nonisolated private static func agentCall(_ id: String, status: String? = nil) -> JSONValue {
        var update: [String: JSONValue] = [
            "sessionUpdate": .string(status == nil ? "tool_call" : "tool_call_update"), "toolCallId": .string(id),
            "_meta": .object(["claudeCode": .object(["toolName": .string("Agent")])]),
        ]
        if let status { update["status"] = .string(status) } else {
            update["title"] = .string("Task")
            update["rawInput"] = .object(["description": .string("Map the API"), "subagent_type": .string("Explore")])
        }
        return .object(update)
    }

    /// A subagent reaches the tab's background work (one publish per flush window), and its
    /// call's end ends it.
    func testBackgroundWorkFollowsTheAgentsUpdates() async {
        var flushes: [@MainActor () -> Void] = []
        manager.acpLiveFlushScheduler = { flushes.append($0) }
        let agent = ScriptedAgent()
        let s = await readyTab(agent)
        agent.notify(update: Self.agentCall("toolu_A"))
        await until("flush scheduled") { flushes.count == 1 }
        XCTAssertEqual(session(s.id)?.backgroundWork, [], "nothing published before the flush")
        flushes.removeFirst()()
        XCTAssertEqual(session(s.id)?.backgroundWork.map(\.title), ["Map the API"])
        agent.notify(update: Self.agentCall("toolu_A", status: "completed"))
        await until("end flush scheduled") { flushes.count == 1 }
        flushes.removeFirst()()
        XCTAssertEqual(session(s.id)?.backgroundWork.first?.outcome, .done)
    }

    /// AIR: a subagent's row starts and ends on the agent's word, and a call on the subagent's
    /// own session is that row's activity — it opens on it, and nothing else on the tab sees it.
    func testASubagentsOwnSessionIsItsRowsActivity() async {
        manager.acpLiveFlushScheduler = { work in MainActor.assumeIsolated { work() } }
        let agent = ScriptedAgent()
        let s = await readyTab(agent)
        agent.notify(update: .object([
            "sessionUpdate": .string("subagent_spawned"), "subagentSessionId": .string("sub1"),
            "name": .string("Map the API"), "task": .string("Read the routes"),
        ]))
        agent.notify(update: .object([
            "sessionUpdate": .string("tool_call"), "toolCallId": .string("toolu_child"), "title": .string("ls"),
            "status": .string("pending"),
            "_meta": .object(["claudeCode": .object([
                "toolName": .string("Bash"), "parentToolUseId": .string("toolu_never_sent"),
            ])]),
        ]), session: "sub1")
        agent.notify(update: .object([
            "sessionUpdate": .string("subagent_state_update"), "subagentSessionId": .string("sub1"),
            "state": .string("completed"),
        ]))
        await until("the subagent ended") { session(s.id)?.backgroundWork.first?.outcome == .done }
        let row = session(s.id)!.backgroundWork[0]
        XCTAssertEqual(row.id, "sub1")
        XCTAssertEqual(row.title, "Map the API")
        let activity = await manager.backgroundActivity(s.id, item: row)
        guard case let .calls(entries) = activity else { return XCTFail("\(activity)") }
        XCTAssertEqual(entries.map(\.id), ["toolu_child"])
        XCTAssertFalse(session(s.id)?.acpLiveOutput.keys.contains("toolu_child") == true)
        let mirror = (try? String(contentsOfFile: s.transcriptPath ?? "", encoding: .utf8)) ?? ""
        XCTAssertFalse(mirror.contains("toolu_child"), "a subagent's call is not the tab's transcript")
    }

    /// AIR: a background subagent's calls arrive on its own session, not the tab's. They are the tab
    /// working all the same, so an idle-reaped scratch tab is kept while its subagent runs.
    func testChildSessionTrafficKeepsAScratchTabFromTheReaper() async {
        let keeper = await readyTab(callsign: "keeper")
        let agent = ScriptedAgent()
        scripted.append(agent)
        let s = manager.commissionACP(agent: sandbox, callsign: "bg", scratch: true)
        await until("handshake") { session(s.id)?.status == .idle }
        manager.selectedID = keeper.id
        let stale = Date().addingTimeInterval(-3600)
        manager.update(s.id) {
            $0.lastActivityAt = stale
            $0.spawnedAt = stale
        }
        agent.notify(update: .object([
            "sessionUpdate": .string("tool_call"), "toolCallId": .string("toolu_child"), "title": .string("ls"),
            "status": .string("pending"),
        ]), session: "sub1")
        await until("the child update landed") { (session(s.id)?.lastActivityAt ?? stale) > stale }
        manager.reapIdleScratchTabs()
        XCTAssertNotNil(session(s.id), "a scratch tab whose subagent is working was reaped")
    }

    /// AIR rows end on the agent's word, which may never come (an end state it names otherwise, an
    /// agent that died): a subagent's row and an async task's row can be hidden like any ACP row, and
    /// a late update for one hidden does not bring it back.
    func testAirRowsCanBeDismissed() async {
        manager.acpLiveFlushScheduler = { work in MainActor.assumeIsolated { work() } }
        let agent = ScriptedAgent()
        let s = await readyTab(agent)
        agent.notify(update: .object([
            "sessionUpdate": .string("subagent_spawned"), "subagentSessionId": .string("sub1"),
            "name": .string("Map the API"), "task": .string("Read the routes"),
        ]))
        agent.notify(update: .object([
            "sessionUpdate": .string("async_task_spawned"), "asyncTaskId": .string("task1"),
            "name": .string("Tail the log"), "taskType": .string("shell"),
        ]))
        await until("both rows") { session(s.id)?.backgroundWork.count == 2 }
        let rows = session(s.id)!.backgroundWork
        XCTAssertEqual(Set(rows.map(\.id)), ["sub1", "task1"])
        XCTAssertTrue(rows.allSatisfy(\.endReported))
        XCTAssertTrue(rows.allSatisfy { BackgroundWork.canDismiss($0) }, "an AIR row can be hidden while it runs")

        for row in rows { manager.dismissBackgroundItem(s.id, id: row.id) }
        XCTAssertEqual(session(s.id)?.backgroundWork, [])
        agent.notify(update: .object([
            "sessionUpdate": .string("subagent_state_update"), "subagentSessionId": .string("sub1"),
            "state": .string("completed"),
        ]))
        agent.notify(update: .object([
            "sessionUpdate": .string("async_task_state_update"), "asyncTaskId": .string("task1"),
            "state": .string("completed"),
        ]))
        // A marker after them: once it shows, the two state updates were handled.
        agent.notify(update: .object([
            "sessionUpdate": .string("subagent_spawned"), "subagentSessionId": .string("marker"),
            "name": .string("Marker"),
        ]))
        await until("the later updates were read") { session(s.id)?.backgroundWork.map(\.id) == ["marker"] }
        XCTAssertEqual(session(s.id)?.backgroundWork.map(\.id), ["marker"], "a hidden row came back")
    }

    /// A load's replay is history: nothing it shows is running once the session has started.
    func testALoadsReplayLeavesNoRunningWork() async throws {
        manager.acpLiveFlushScheduler = { work in MainActor.assumeIsolated { work() } }
        let agent = ScriptedAgent(capabilities: .object(["loadSession": .bool(true)]))
        agent.on("session/load") { [agent] p in
            let sid = p["sessionId"]?.stringValue ?? ""
            // A foreground subagent, an async one, a background command and an ordinary call.
            agent.notify(update: SessionManagerAcpTests.agentCall("toolu_old"), session: sid)
            agent.notify(update: .object([
                "sessionUpdate": .string("tool_call_update"), "toolCallId": .string("toolu_async"),
                "_meta": .object(["claudeCode": .object([
                    "toolName": .string("Agent"),
                    "toolResponse": .object(["status": .string("async_launched"), "agentId": .string("a1")]),
                ])]),
            ]), session: sid)
            agent.notify(update: .object([
                "sessionUpdate": .string("tool_call"), "toolCallId": .string("toolu_bash"), "title": .string("Bash"),
                "status": .string("pending"),
                "rawInput": .object(["command": .string("sleep 99"), "run_in_background": .bool(true)]),
                "_meta": .object(["claudeCode": .object(["toolName": .string("Bash")])]),
            ]), session: sid)
            agent.notify(update: .object([
                "sessionUpdate": .string("tool_call"), "toolCallId": .string("toolu_read"), "title": .string("Read"),
                "status": .string("pending"), "rawInput": .object(["file_path": .string("/p/a")]),
                "_meta": .object(["claudeCode": .object(["toolName": .string("Read")])]),
            ]), session: sid)
            return .result(.null)
        }
        scripted.append(agent)
        let record = OpenSessionRecord(cwd: agentCwd, sessionID: UUID().uuidString.lowercased(), callsign: "c",
                                       acpAgentName: "Sandbox", acpSessionID: "acp-1")
        let s = manager.restoreACP(record, agent: sandbox, acpSessionID: "acp-1")
        await until("restored") { session(s.id)?.status == .idle }
        XCTAssertEqual(session(s.id)?.backgroundWork, [])
        XCTAssertEqual(manager.acpBackground[s.id]?.items ?? [], [], "the replay never reached the tracker")
    }

    /// A tab closed while an update was in flight must not get a tracker back.
    func testALateUpdateForAClosedTabLeavesNoTracker() async {
        let s = await readyTab(ScriptedAgent())
        manager.delete(s.id)
        manager.acpUpdate(s.id, .toolCall(
            id: "toolu_A", title: "Task", kind: nil, status: nil, rawInput: nil, locations: []))
        XCTAssertNil(manager.acpBackground[s.id])
    }

    /// The agent gone: nothing it started still runs.
    func testADeadAgentLeavesNoRunningWork() async {
        manager.acpLiveFlushScheduler = { work in MainActor.assumeIsolated { work() } }
        let agent = ScriptedAgent()
        let s = await readyTab(agent)
        agent.notify(update: Self.agentCall("toolu_A"))
        await until("tracked") { session(s.id)?.backgroundWork.count == 1 }
        agent.fake.finish()
        await until("cleared") { session(s.id)?.backgroundWork.isEmpty == true }
    }

    /// An ACP subagent's row opens on its calls, newest first.
    func testAnACPSubagentsActivityIsItsCalls() async throws {
        manager.acpLiveFlushScheduler = { work in MainActor.assumeIsolated { work() } }
        let agent = ScriptedAgent()
        let s = await readyTab(agent)
        agent.notify(update: Self.agentCall("toolu_A"))
        for (id, title) in [("c1", "Read a.swift"), ("c2", "Grep TODO")] {
            agent.notify(update: .object([
                "sessionUpdate": .string("tool_call"), "toolCallId": .string(id), "title": .string(title),
                "status": .string("pending"), "rawInput": .object(["x": .string("y")]),
                "_meta": .object(["claudeCode": .object(["toolName": .string("Read"),
                                                          "parentToolUseId": .string("toolu_A")])]),
            ]))
        }
        await until("calls counted") { session(s.id)?.backgroundWork.first?.toolUses == 2 }
        let row = try XCTUnwrap(session(s.id)?.backgroundWork.first)
        guard case let .calls(entries) = await manager.backgroundActivity(s.id, item: row) else { return XCTFail() }
        XCTAssertEqual(entries.map(\.id), ["c2", "c1"])
    }

    /// The turn ending under a running foreground subagent (a cancel) ends its row `stopped`.
    func testATurnEndingUnderAForegroundSubagentStopsItsRow() async {
        manager.acpLiveFlushScheduler = { work in MainActor.assumeIsolated { work() } }
        let agent = ScriptedAgent()
        let s = await readyTab(agent)
        XCTAssertTrue(manager.send(s.id, text: "go"))
        await until("prompt sent") { agent.heldPrompts == 1 }
        agent.notify(update: Self.agentCall("toolu_A"))
        await until("tracked") { session(s.id)?.backgroundWork.count == 1 }
        XCTAssertNil(session(s.id)?.backgroundWork.first?.outcome)
        agent.endPrompt("cancelled")
        await until("stopped") { session(s.id)?.backgroundWork.first?.outcome == .stopped }
    }

    /// Dismissing an ACP row drops it from the tracker and records the id.
    func testDismissingAnACPRowDropsItFromTheTracker() async {
        manager.acpLiveFlushScheduler = { work in MainActor.assumeIsolated { work() } }
        let agent = ScriptedAgent()
        let s = await readyTab(agent)
        agent.notify(update: Self.agentCall("toolu_A"))
        await until("tracked") { session(s.id)?.backgroundWork.count == 1 }
        manager.dismissBackgroundItem(s.id, id: "toolu_A")
        XCTAssertEqual(session(s.id)?.backgroundDismissed, ["toolu_A"])
        XCTAssertEqual(session(s.id)?.backgroundWork, [])
        XCTAssertEqual(manager.acpBackground[s.id]?.items, [])
    }

    /// The tick prunes a lingering ended row, and closing the tab drops the tracker.
    func testTheTickPrunesAndClosingDropsTheTracker() async {
        manager.acpLiveFlushScheduler = { work in MainActor.assumeIsolated { work() } }
        let agent = ScriptedAgent()
        let s = await readyTab(agent)
        agent.notify(update: Self.agentCall("toolu_A"))
        agent.notify(update: Self.agentCall("toolu_A", status: "completed"))
        await until("ended") { session(s.id)?.backgroundWork.first?.outcome == .done }
        manager.refreshBackgroundWork(s.id, now: Date().addingTimeInterval(BackgroundWork.linger + 1))
        XCTAssertEqual(session(s.id)?.backgroundWork, [])
        manager.delete(s.id)
        XCTAssertNil(manager.acpBackground[s.id])
    }

    // MARK: - Usage

    func testAUsageUpdateSetsTheTabsContext() async throws {
        let s = await readyTab()
        manager.acpUpdate(
            s.id, .usage(context: ContextUsage(used: 10, size: 100, model: "claude-opus-5-5"), weekly: nil))
        let first = try XCTUnwrap(session(s.id)?.contextUsage)
        XCTAssertTrue(first.sameReading(ContextUsage(used: 10, size: 100, model: "claude-opus-5-5")))
        XCTAssertLessThan(abs(first.asOf.timeIntervalSinceNow), 5, "stamped as it arrives")
        manager.acpUpdate(s.id, .usage(context: ContextUsage(used: 4, size: 100, model: nil), weekly: nil))
        XCTAssertEqual(session(s.id)?.contextUsage?.used, 4, "replaced, never accumulated (a compaction drops it)")
    }

    /// The probe seam takes the live path: an injected update lands as the agent's would.
    func testAnInjectedUpdateTakesTheLivePath() async throws {
        let s = await readyTab()
        manager.injectACPUpdate(s.id, .usage(context: ContextUsage(used: 7, size: 100, model: nil), weekly: nil))
        XCTAssertEqual(session(s.id)?.contextUsage?.used, 7)
    }

    /// An agent reports usage after every model query: the same numbers publish once, and again only
    /// once the stored time is a minute old (so the hover's "as of" moves).
    func testTheSameReadingPublishesOnceAMinute() async {
        let s = await readyTab()
        var publishes = 0
        let sub = manager.$sessions.dropFirst().sink { _ in publishes += 1 }
        defer { sub.cancel() }
        let reading = ContextUsage(used: 10, size: 100, model: "claude-opus-5-5")
        manager.acpUpdate(s.id, .usage(context: reading, weekly: nil))
        manager.acpUpdate(s.id, .usage(context: reading, weekly: nil))
        XCTAssertEqual(publishes, 1, "two identical readings in quick succession publish once")
        manager.acpUpdate(s.id, .usage(context: ContextUsage(used: 11, size: 100, model: "claude-opus-5-5"),
                                       weekly: nil))
        XCTAssertEqual(publishes, 2, "new numbers publish at once")
        let now = Date()
        var old = reading
        old.asOf = now.addingTimeInterval(-61)
        XCTAssertFalse(SessionManager.contextIsCurrent(old, given: reading, replayed: false, now: now),
                       "a minute-old time is refreshed")
        old.asOf = now.addingTimeInterval(-30)
        XCTAssertTrue(SessionManager.contextIsCurrent(old, given: reading, replayed: false, now: now))
    }

    /// A replay's reading is history: stored with no time, so the hover claims no "as of".
    func testAReplayedReadingCarriesNoTime() async {
        let s = await readyTab()
        manager.acpUpdate(s.id, .usage(context: ContextUsage(used: 7, size: 10, model: nil), weekly: nil),
                          replayed: true)
        XCTAssertEqual(session(s.id)?.contextUsage?.asOf, .distantPast)
        XCTAssertFalse(session(s.id)?.contextUsage?.hasTime ?? true)
        XCTAssertTrue(SessionManager.contextIsCurrent(session(s.id)?.contextUsage,
                                                      given: ContextUsage(used: 7, size: 10, model: nil),
                                                      replayed: true, now: Date()),
                      "the same replayed reading again publishes nothing")
        manager.acpUpdate(s.id, .usage(context: ContextUsage(used: 7, size: 10, model: nil), weekly: nil))
        XCTAssertTrue(session(s.id)?.contextUsage?.hasTime ?? false, "a live reading of the same numbers gets a time")
    }

    func testACompletedCompactionStampsTheTab() async {
        let s = await readyTab()
        manager.acpUpdate(s.id, .compaction(status: "in_progress", error: nil))
        XCTAssertNil(session(s.id)?.lastCompactionAt)
        manager.acpUpdate(s.id, .compaction(status: "failed", error: "Too short."))
        XCTAssertNil(session(s.id)?.lastCompactionAt, "a failed compaction compacted nothing")
        manager.acpUpdate(s.id, .compaction(status: "completed", error: nil), replayed: true)
        XCTAssertNil(session(s.id)?.lastCompactionAt, "a replay's compaction is history")
        manager.acpUpdate(s.id, .compaction(status: "completed", error: nil))
        XCTAssertLessThan(abs(session(s.id)?.lastCompactionAt?.timeIntervalSinceNow ?? 99), 5)
    }

    func testAWeeklyReadingIsTheAgentsForEveryTabOnIt() async {
        let a = await readyTab(callsign: "one")
        let b = await readyTab(callsign: "two")
        let week = WeeklyUsage(utilization: 5, resetsAt: Date().addingTimeInterval(86_400))
        manager.acpUpdate(a.id, .usage(context: ContextUsage(used: 1, size: 10, model: nil), weekly: week))
        let reading = manager.agentUsage["Sandbox"]
        XCTAssertEqual(reading?.usage, week)
        XCTAssertEqual(reading?.agentName, "Sandbox")
        XCTAssertTrue(reading?.eligible ?? false)
        XCTAssertNil(session(b.id)?.contextUsage, "context stays per tab")
        // A later reading without a weekly window keeps the last one.
        manager.acpUpdate(b.id, .usage(context: ContextUsage(used: 2, size: 10, model: nil), weekly: nil))
        XCTAssertEqual(manager.agentUsage["Sandbox"]?.usage, week)
    }

    func testAReplayedWeeklyReadingIsIgnoredButItsContextCounts() async {
        let s = await readyTab()
        let week = WeeklyUsage(utilization: 50, resetsAt: Date().addingTimeInterval(86_400))
        manager.acpUpdate(
            s.id, .usage(context: ContextUsage(used: 7, size: 10, model: nil), weekly: week), replayed: true)
        XCTAssertNil(manager.agentUsage["Sandbox"], "a replay's rate limit is history")
        XCTAssertEqual(session(s.id)?.contextUsage?.used, 7, "the replay's last reading is the tab's context")
    }
}
