import XCTest
@testable import AdmiralCore

/// A tab that needs the user — `notify`, or an AskUserQuestion by either path — is flagged
/// (`AgentSession.needsAttention`) and notifies through the one routine; the flag holds until
/// the user selects the tab or answers it.
@MainActor
final class AttentionTests: XCTestCase {
    private var base: URL!
    private var manager: SessionManager!
    private var bridge: BridgeCore!
    private var server: MCPServer!
    private var posts: [(UUID, NotificationKind, String, String)] = []
    private let sid = "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee"

    override func setUp() async throws {
        base = FileManager.default.temporaryDirectory.appendingPathComponent("attention-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        manager = SessionManager(host: FakeTerminalHost(), claudeHome: URL(fileURLWithPath: "/tmp/admiral-none"),
                                 executablePath: "/bin/echo", supportDir: base)
        manager.register(AgentSession(callsign: "alice", cwd: "/a", claudeSessionID: sid, token: "A"),
                         handle: FakeTerminalHost.Handle(pid: 1))
        manager.register(AgentSession(callsign: "bob", cwd: "/b", token: "B"), handle: FakeTerminalHost.Handle(pid: 2))
        bridge = BridgeCore(manager: manager)
        bridge.postNotification = { [weak self] in self?.posts.append(($0, $1, $2, $3)) }
        server = MCPServer(bridge: bridge)
    }
    override func tearDown() async throws { try? FileManager.default.removeItem(at: base) }

    private var alice: AgentSession { manager.sessions.first { $0.callsign == "alice" }! }
    private var bob: AgentSession { manager.sessions.first { $0.callsign == "bob" }! }

    @discardableResult
    private func call(_ tool: String, _ args: [String: Any], token: String = "A") -> [String: Any] {
        let request: [String: Any] = ["jsonrpc": "2.0", "id": 1, "method": "tools/call",
                                      "params": ["name": tool, "arguments": args]]
        let data = server.handle(requestData: try! JSONSerialization.data(withJSONObject: request), sessionToken: token)
        return ((try? JSONSerialization.jsonObject(with: data)) as? [String: Any])?["result"] as? [String: Any] ?? [:]
    }

    private func rpc(_ method: String) -> [String: Any] {
        let request: [String: Any] = ["jsonrpc": "2.0", "id": 1, "method": method]
        let data = server.handle(requestData: try! JSONSerialization.data(withJSONObject: request), sessionToken: "A")
        return ((try? JSONSerialization.jsonObject(with: data)) as? [String: Any])?["result"] as? [String: Any] ?? [:]
    }

    private let questions: [String: Any] = ["questions": [[
        "question": "Ship to prod?", "header": "Ship", "multiSelect": false,
        "options": [["label": "Yes", "description": ""], ["label": "No", "description": ""]],
    ]]]

    // MARK: - What sessions are told

    func testEverySessionIsToldToNotifyWhenItNeedsTheUser() {
        let instructions = rpc("initialize")["instructions"] as? String ?? ""
        XCTAssertTrue(instructions.contains(AttentionInstructions.builtIn))
        XCTAssertTrue(instructions.contains("Whenever you need the user's input"))
        XCTAssertTrue(instructions.contains("call notify"))
    }

    func testNotifyIsDescribedAsNeedingTheUserNotAsAnyNotification() throws {
        let tools = rpc("tools/list")["tools"] as? [[String: Any]] ?? []
        let notify = try XCTUnwrap(tools.first { $0["name"] as? String == "notify" })
        let text = try XCTUnwrap(notify["description"] as? String)
        XCTAssertTrue(text.contains("whenever you need their input"))
        XCTAssertTrue(text.contains("not for progress, results or FYIs"))
        XCTAssertFalse(text.contains("rare"))
        XCTAssertFalse(text.contains("finished long task"))
    }

    // MARK: - Raising

    func testNotifyRaisesTheCallersFlagOnly() {
        call("notify", ["body": "Approve the migration?"])
        XCTAssertTrue(alice.needsAttention)
        XCTAssertFalse(bob.needsAttention)
        XCTAssertEqual(posts.map(\.1), [.agent])
    }

    /// The built-in AskUserQuestion reaches the app as the hook helper's `notify` (kind
    /// question): it raises the flag like any notify.
    func testTheBuiltInAskUserQuestionRaisesTheFlag() throws {
        let note = try XCTUnwrap(HookNotification.from(event: "PreToolUse", payload: try JSONSerialization.data(
            withJSONObject: ["tool_name": "AskUserQuestion", "tool_input": questions])))
        let envelope = try XCTUnwrap(JSONSerialization.jsonObject(with: HookNotifier.envelope(note, token: "A")) as? [String: Any])
        let params = try XCTUnwrap((envelope["request"] as? [String: Any])?["params"] as? [String: Any])
        call("notify", try XCTUnwrap(params["arguments"] as? [String: Any]))
        XCTAssertTrue(alice.needsAttention)
        XCTAssertEqual(posts.map(\.1), [.question])
        XCTAssertEqual(posts.first?.2, "@alice is asking")
        XCTAssertEqual(posts.first?.3, "Ship to prod?")
    }

    /// The chat mirror (the built-in is denied in Chat) used to notify nobody.
    func testTheChatMirrorRunsTheSameRoutine() {
        ChatLedger.setMode(.chat, base: base, session: sid)
        XCTAssertEqual(call("AskUserQuestion", questions)["isError"] as? Bool, false)
        XCTAssertTrue(alice.needsAttention)
        XCTAssertEqual(posts.count, 1)
        XCTAssertEqual(posts.first?.0, alice.id)
        XCTAssertEqual(posts.first?.1, .question)
        XCTAssertEqual(posts.first?.2, "@alice is asking")
        XCTAssertEqual(posts.first?.3, "Ship to prod?")
    }

    func testARefusedMirrorCallRaisesNothing() {
        ChatLedger.setMode(.terminal, base: base, session: sid)
        XCTAssertEqual(call("AskUserQuestion", questions)["isError"] as? Bool, true)
        XCTAssertFalse(alice.needsAttention)
        XCTAssertTrue(posts.isEmpty)
    }

    /// Only asking for the user raises it: idle / permission "needs you", done and terminal
    /// notifications do not.
    func testOtherKindsDoNotRaiseTheFlag() {
        for kind in ["needsInput", "done", "terminal", "nudge"] {
            call("notify", ["body": "x", "kind": kind])
        }
        XCTAssertFalse(alice.needsAttention)
        XCTAssertEqual(posts.count, 4)
    }

    // MARK: - Clearing

    func testItStaysUntilTheUserAttends() {
        manager.selectedID = bob.id
        call("notify", ["body": "Need a decision"])
        manager.selectedID = bob.id          // looking elsewhere does not clear it
        _ = manager.sendTyped(bob.id, text: "hi")
        XCTAssertTrue(alice.needsAttention)
    }

    func testSelectingTheTabClearsIt() {
        call("notify", ["body": "Need a decision"])
        manager.selectedID = alice.id
        XCTAssertFalse(alice.needsAttention)
    }

    func testTypingIntoTheTabClearsIt() {
        manager.selectedID = alice.id
        call("notify", ["body": "Need a decision"])
        XCTAssertTrue(alice.needsAttention, "raised even while selected: they may be in another app")
        _ = manager.sendTyped(alice.id, text: "go ahead")
        XCTAssertFalse(alice.needsAttention)
    }

    func testAnsweringTheQuestionCardClearsIt() {
        ChatLedger.setMode(.chat, base: base, session: sid)
        call("AskUserQuestion", questions)
        let asked = [AskQuestion(question: "Ship to prod?", header: "Ship", options: [])]
        _ = manager.answerAsk(alice.id, questions: asked, answers: ["Yes"])
        XCTAssertFalse(alice.needsAttention)
    }

    // MARK: - Notices (any notification, with the badge on)

    func testANoticeBadgesTheTabWithoutAskingForTheUser() {
        manager.selectedID = bob.id
        manager.raiseNotice(alice.id)
        XCTAssertTrue(alice.flagged)
        XCTAssertFalse(alice.needsAttention)
        manager.selectedID = alice.id
        XCTAssertFalse(alice.flagged, "selecting it clears it")
        manager.raiseNotice(alice.id)
        _ = manager.sendTyped(alice.id, text: "go")
        XCTAssertFalse(alice.flagged, "typing into it clears it")
    }

    /// Admiral in the background, its selected tab goes idle: coming back shows that tab, and
    /// selecting it again would change nothing.
    func testComingBackToAdmiralClearsTheSelectedTabsNoticeOnly() {
        manager.selectedID = alice.id
        manager.raiseNotice(alice.id)
        manager.raiseNotice(bob.id)
        manager.clearSelectedNotice()
        XCTAssertFalse(alice.flagged)
        XCTAssertTrue(bob.flagged)
        call("notify", ["body": "Need a decision"])
        manager.clearSelectedNotice()
        XCTAssertTrue(alice.needsAttention, "a question waits for an answer")
    }
}
