import XCTest
@testable import AdmiralCore

/// The JetBrains AIR lifecycle updates claude-agent-acp sends once the client opts in at
/// `initialize`. Fixtures are verbatim `params.update` objects from a real 0.100.0 session.
final class AcpLifecycleDecodeTests: XCTestCase {
    private func decodeAll(_ update: String, session: String = "S") -> [AcpUpdate] {
        let p = try! JSONDecoder().decode(
            JSONValue.self, from: Data(#"{"sessionId":"\#(session)","update":\#(update)}"#.utf8))
        return AcpUpdate.decode(p)?.updates ?? []
    }

    func testSubagentSpawned() {
        let u = decodeAll("""
        {"sessionUpdate": "subagent_spawned", "subagentSessionId": "a1a299b23388e5f2d", \
        "name": "Sleep then PONG", "task": "Run `sleep 25` with the Bash tool, then reply with the word PONG. \
        Do nothing else; do not edit or create any files.", "prompt": "Run `sleep 25` with the Bash tool, then \
        reply with the word PONG. Do nothing else; do not edit or create any files.", "capabilities": {}}
        """)
        XCTAssertEqual(u, [.subagentStarted(
            id: "a1a299b23388e5f2d",
            name: "Sleep then PONG",
            task: "Run `sleep 25` with the Bash tool, then reply with the word PONG. "
                + "Do nothing else; do not edit or create any files.")])
    }

    func testSubagentStateUpdate() {
        let u = decodeAll("""
        {"sessionUpdate": "subagent_state_update", "subagentSessionId": "a1a299b23388e5f2d", \
        "state": "completed"}
        """)
        XCTAssertEqual(u, [.subagentState(id: "a1a299b23388e5f2d", state: "completed")])
    }

    func testAsyncTaskSpawned() {
        let u = decodeAll("""
        {"sessionUpdate": "async_task_spawned", "asyncTaskId": "bsdukjyhz", \
        "name": "Sleep 40s then print bg-done", "taskType": "shell", \
        "description": "Sleep 40s then print bg-done", "showInTranscript": false, "canStop": true, \
        "toolCallId": "toolu_019RJTKVLXCiDTNehGi9uSiK"}
        """)
        XCTAssertEqual(u, [.asyncTaskStarted(
            id: "bsdukjyhz", name: "Sleep 40s then print bg-done", taskType: "shell",
            toolCallID: "toolu_019RJTKVLXCiDTNehGi9uSiK")])
    }

    func testAsyncTaskStateUpdate() {
        let u = decodeAll("""
        {"sessionUpdate": "async_task_state_update", "asyncTaskId": "bzoiupmkk", "state": "completed"}
        """)
        XCTAssertEqual(u, [.asyncTaskState(id: "bzoiupmkk", state: "completed")])
    }

    func testRFDSubagentUpdateStaysUnknown() {
        let u = decodeAll(#"{"sessionUpdate":"subagent_update","subagentSessionId":"x"}"#)
        XCTAssertEqual(u, [.unknown("subagent_update")])
    }
}
