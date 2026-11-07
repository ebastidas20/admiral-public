import XCTest
@testable import AdmiralCore

/// claude-agent-acp's updates folded into rows: a foreground subagent from start to end, an async
/// one and a background command from their launch (their end is never reported), a monitor to its
/// expiry, and a TaskStop.
final class AcpBackgroundTrackerTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_800_000_000)
    private var tracker = AcpBackgroundTracker()

    private func feed(_ update: String, at seconds: TimeInterval = 0) {
        let wire = Data(#"{"sessionId":"S","update":\#(update)}"#.utf8)
        let params = try! JSONDecoder().decode(JSONValue.self, from: wire)
        for u in AcpUpdate.decode(params)?.updates ?? [] { _ = tracker.apply(u, now: t0.addingTimeInterval(seconds)) }
    }

    private func agentCall(_ id: String, input: String, at seconds: TimeInterval = 0) {
        feed(#"{"sessionUpdate":"tool_call","toolCallId":"\#(id)","name":"Agent","title":"Task","kind":"think","status":"pending","rawInput":{},"content":[],"_meta":{"claudeCode":{"toolName":"Agent"}}}"#, at: seconds)
        feed(#"{"sessionUpdate":"tool_call_update","toolCallId":"\#(id)","rawInput":\#(input),"_meta":{"claudeCode":{"toolName":"Agent"}}}"#, at: seconds)
    }

    func testAForegroundSubagentRunsWithItsCallsAndEnds() throws {
        agentCall("toolu_A",
                  input: #"{"subagent_type":"Explore","description":"Map the API","run_in_background":false}"#)
        feed(#"{"sessionUpdate":"tool_call_update","toolCallId":"toolu_A","status":"in_progress","_meta":{"claudeCode":{"toolName":"Agent","toolResponse":{"elapsedTimeSeconds":30}}}}"#, at: 30)
        feed(#"{"sessionUpdate":"tool_call","toolCallId":"toolu_C","name":"Read","kind":"read","status":"pending","title":"Read a.swift","rawInput":{"file_path":"/p/a.swift"},"_meta":{"claudeCode":{"toolName":"Read","parentToolUseId":"toolu_A"}}}"#, at: 31)
        let row = try XCTUnwrap(tracker.items.first)
        XCTAssertEqual(tracker.items.count, 1, "a subagent's call is its activity, not a row")
        XCTAssertEqual(row.kind, .subagent)
        XCTAssertEqual(row.title, "Map the API")
        XCTAssertEqual(row.detail, "Explore")
        XCTAssertTrue(row.endReported)
        XCTAssertEqual(row.toolUses, 1)
        XCTAssertEqual(row.lastActivity, "Read a.swift")
        XCTAssertEqual(row.activity, .agentCalls)
        XCTAssertEqual(tracker.children["toolu_A"]?.map(\.id), ["toolu_C"])
        feed(#"{"sessionUpdate":"tool_call_update","toolCallId":"toolu_C","status":"completed","_meta":{"claudeCode":{"toolName":"Read","parentToolUseId":"toolu_A"}}}"#, at: 32)
        guard case let .tool(child)? = tracker.children["toolu_A"]?.first?.kind else { return XCTFail() }
        XCTAssertEqual(child.status, .completed)
        feed(#"{"sessionUpdate":"tool_call_update","toolCallId":"toolu_A","status":"completed","_meta":{"claudeCode":{"toolName":"Agent"}}}"#, at: 76)
        XCTAssertEqual(tracker.items.first?.endedAt, t0.addingTimeInterval(76))
        XCTAssertEqual(tracker.items.first?.outcome, .done)
        XCTAssertNil(tracker.items.first?.tokens, "claude-agent-acp never reports a subagent's tokens")
    }

    /// A subagent a subagent starts is its parent's activity, never a row of its own — and its
    /// calls count toward the top-level row.
    func testANestedSubagentIsItsParentsActivity() {
        agentCall("toolu_A", input: #"{"subagent_type":"Explore","description":"Map the API"}"#)
        feed(#"{"sessionUpdate":"tool_call","toolCallId":"toolu_N","name":"Agent","title":"Task","kind":"think","status":"pending","rawInput":{"description":"Inner","subagent_type":"Explore"},"_meta":{"claudeCode":{"toolName":"Agent","parentToolUseId":"toolu_A"}}}"#, at: 5)
        feed(#"{"sessionUpdate":"tool_call","toolCallId":"toolu_R","name":"Read","kind":"read","status":"pending","title":"Read b.swift","rawInput":{"file_path":"/p/b.swift"},"_meta":{"claudeCode":{"toolName":"Read","parentToolUseId":"toolu_N"}}}"#, at: 6)
        XCTAssertEqual(tracker.items.map(\.id), ["toolu_A"])
        XCTAssertEqual(tracker.children["toolu_A"]?.map(\.id), ["toolu_N", "toolu_R"])
        XCTAssertEqual(tracker.items.first?.toolUses, 2)
        XCTAssertEqual(tracker.items.first?.lastActivity, "Read b.swift")
    }

    /// Picked up mid-run (a heartbeat before any call was seen), the row starts that long ago.
    func testAHeartbeatAloneStartsTheRowThatLongAgo() {
        feed(#"{"sessionUpdate":"tool_call_update","toolCallId":"toolu_A","_meta":{"claudeCode":{"toolName":"Agent","toolResponse":{"elapsedTimeSeconds":60}}}}"#, at: 100)
        XCTAssertEqual(tracker.items.first?.startedAt, t0.addingTimeInterval(40))
    }

    /// A seen row starts at its first update; a heartbeat moves that earlier, never later.
    func testAHeartbeatMovesASeenRowsStartEarlierOnly() {
        agentCall("toolu_A", input: #"{"subagent_type":"Explore","description":"Map the API"}"#, at: 100)
        feed(#"{"sessionUpdate":"tool_call_update","toolCallId":"toolu_A","_meta":{"claudeCode":{"toolName":"Agent","toolResponse":{"elapsedTimeSeconds":60}}}}"#, at: 110)
        XCTAssertEqual(tracker.items.first?.startedAt, t0.addingTimeInterval(50))
        feed(#"{"sessionUpdate":"tool_call_update","toolCallId":"toolu_A","_meta":{"claudeCode":{"toolName":"Agent","toolResponse":{"elapsedTimeSeconds":5}}}}"#, at: 120)
        XCTAssertEqual(tracker.items.first?.startedAt, t0.addingTimeInterval(50))
    }

    func testAnAsyncSubagentIsLaunchedAndItsEndIsNeverClaimed() {
        agentCall("toolu_B", input: #"{"subagent_type":"general-purpose","description":"Scan prior work"}"#)
        feed(#"{"sessionUpdate":"tool_call_update","toolCallId":"toolu_B","_meta":{"claudeCode":{"toolResponse":{"isAsync":true,"status":"async_launched","agentId":"a0000000000000000","description":"Scan prior work"},"toolName":"Agent"}}}"#, at: 1)
        feed(#"{"sessionUpdate":"tool_call_update","toolCallId":"toolu_B","status":"completed","_meta":{"claudeCode":{"toolName":"Agent"}}}"#, at: 1)
        feed(#"{"sessionUpdate":"tool_call","toolCallId":"toolu_E","name":"Bash","kind":"execute","status":"pending","title":"git fetch","rawInput":{"command":"git fetch"},"_meta":{"claudeCode":{"toolName":"Bash","parentToolUseId":"toolu_B"}}}"#, at: 40)
        let row = tracker.items.first
        XCTAssertEqual(row?.background, true)
        XCTAssertEqual(row?.endReported, false)
        XCTAssertEqual(row?.taskID, "a0000000000000000")
        XCTAssertNil(row?.endedAt, "the launch call completing is not the subagent ending")
        XCTAssertEqual(row?.lastActivityAt, t0.addingTimeInterval(40))
    }

    func testABackgroundCommandFindsItsOutputFileAndATaskStopEndsIt() {
        feed(#"{"sessionUpdate":"tool_call","toolCallId":"toolu_D","name":"Bash","title":"Terminal","kind":"execute","status":"pending","rawInput":{},"content":[{"type":"terminal","terminalId":"toolu_D"}],"_meta":{"claudeCode":{"toolName":"Bash"},"terminal_info":{"terminal_id":"toolu_D"}}}"#)
        feed(#"{"sessionUpdate":"tool_call_update","toolCallId":"toolu_D","rawInput":{"command":"swift test","description":"Run the tests","run_in_background":true},"_meta":{"claudeCode":{"toolName":"Bash"}}}"#)
        feed(#"{"sessionUpdate":"tool_call_update","toolCallId":"toolu_D","_meta":{"claudeCode":{"toolResponse":{"stdout":"","backgroundTaskId":"b0000000a"},"toolName":"Bash"}}}"#)
        feed(#"{"sessionUpdate":"tool_call_update","toolCallId":"toolu_D","_meta":{"terminal_output":{"terminal_id":"toolu_D","data":"Command running in background with ID: b0000000a. Output is being written to: /tmp/u/p/s/tasks/b0000000a.output. You will be notified when it completes."}}}"#)
        feed(#"{"sessionUpdate":"tool_call_update","toolCallId":"toolu_D","status":"completed","_meta":{"claudeCode":{"toolName":"Bash"}}}"#)
        XCTAssertEqual(tracker.items.map(\.title), ["Run the tests"])
        XCTAssertEqual(tracker.items.first?.detail, "swift test")
        XCTAssertEqual(tracker.items.first?.taskID, "b0000000a")
        XCTAssertEqual(tracker.items.first?.activity, .agentFile("/tmp/u/p/s/tasks/b0000000a.output"))
        XCTAssertNil(tracker.items.first?.endedAt)
        feed(#"{"sessionUpdate":"tool_call","toolCallId":"toolu_S","name":"TaskStop","title":"TaskStop","kind":"other","status":"pending","rawInput":{},"_meta":{"claudeCode":{"toolName":"TaskStop"}}}"#, at: 9)
        feed(#"{"sessionUpdate":"tool_call_update","toolCallId":"toolu_S","rawInput":{"task_id":"b0000000a"},"_meta":{"claudeCode":{"toolName":"TaskStop"}}}"#, at: 9)
        feed(#"{"sessionUpdate":"tool_call_update","toolCallId":"toolu_S","status":"completed","_meta":{"claudeCode":{"toolName":"TaskStop"}}}"#, at: 9)
        XCTAssertEqual(tracker.items.first?.outcome, .stopped)
        XCTAssertEqual(tracker.items.first?.endedAt, t0.addingTimeInterval(9))
    }

    func testAMonitorExpiresWhenItSaid() {
        feed(#"{"sessionUpdate":"tool_call","toolCallId":"toolu_M","name":"Monitor","title":"Monitor","kind":"other","status":"pending","rawInput":{"description":"watch the deploy","command":"tail -F log"},"_meta":{"claudeCode":{"toolName":"Monitor"}}}"#)
        feed(#"{"sessionUpdate":"tool_call_update","toolCallId":"toolu_M","_meta":{"claudeCode":{"toolResponse":{"taskId":"b0000000m","timeoutMs":1800000,"persistent":false},"toolName":"Monitor"}}}"#)
        XCTAssertEqual(tracker.items.first?.kind, .monitor)
        XCTAssertEqual(tracker.items.first?.expiresAt, t0.addingTimeInterval(1800))
        XCTAssertFalse(tracker.prune(now: t0.addingTimeInterval(1799)), "not yet expired")
        XCTAssertEqual(tracker.items.count, 1)
        XCTAssertTrue(tracker.prune(now: t0.addingTimeInterval(1800)), "an expired monitor is pruned and reported")
        XCTAssertTrue(tracker.items.isEmpty)
    }

    /// A plain call is no row; the tracker reports no change for it.
    func testAPlainCallIsNoRow() {
        let params = try! JSONDecoder().decode(JSONValue.self, from: Data(#"{"sessionId":"S","update":{"sessionUpdate":"tool_call","toolCallId":"t1","title":"Read a","kind":"read","status":"pending","rawInput":{"file_path":"a"},"_meta":{"claudeCode":{"toolName":"Read"}}}}"#.utf8))
        let changed = (AcpUpdate.decode(params)?.updates ?? []).map { tracker.apply($0, now: t0) }
        XCTAssertEqual(changed, [false, false])
        XCTAssertTrue(tracker.items.isEmpty)
    }

    // MARK: - Bounds and lifecycle

    private func apply(_ update: String, at seconds: TimeInterval) -> [Bool] {
        let wire = Data(#"{"sessionId":"S","update":\#(update)}"#.utf8)
        let params = try! JSONDecoder().decode(JSONValue.self, from: wire)
        let now = t0.addingTimeInterval(seconds)
        return (AcpUpdate.decode(params)?.updates ?? []).map { tracker.apply($0, now: now) }
    }

    private func plainCall(_ id: String, parent: String? = nil, at seconds: TimeInterval) {
        let p = parent.map { #","parentToolUseId":"\#($0)""# } ?? ""
        feed(#"{"sessionUpdate":"tool_call","toolCallId":"\#(id)","name":"Write","kind":"edit","status":"pending","title":"Write f","rawInput":{"file_path":"/p/f","content":"a whole file"},"_meta":{"claudeCode":{"toolName":"Write"\#(p)}}}"#, at: seconds)
        feed(#"{"sessionUpdate":"tool_call_update","toolCallId":"\#(id)","status":"completed","_meta":{"claudeCode":{"toolName":"Write"\#(p)}}}"#, at: seconds)
    }

    /// Ended calls are forgotten: only the calls a row still needs are remembered.
    func testEndedCallsAreForgotten() {
        for n in 0..<200 { plainCall("top\(n)", at: 1) }
        XCTAssertEqual(tracker.callCount, 0)
        agentCall("toolu_A", input: #"{"subagent_type":"Explore","description":"Map the API"}"#)
        for n in 0..<200 { plainCall("child\(n)", parent: "toolu_A", at: 2) }
        XCTAssertEqual(tracker.callCount, 1, "only the subagent row's own call")
        XCTAssertEqual(tracker.items.first?.toolUses, 200)
        XCTAssertEqual(tracker.children["toolu_A"]?.count, AcpBackgroundTracker.childCap)
    }

    /// A call keeps only the input keys the tracker reads — never a file's contents.
    func testOnlyTheInputKeysReadAreKept() {
        feed(#"{"sessionUpdate":"tool_call","toolCallId":"toolu_D","name":"Bash","title":"Terminal","kind":"execute","status":"pending","rawInput":{"command":"swift test","run_in_background":true,"timeout":600000,"content":"a whole file"},"_meta":{"claudeCode":{"toolName":"Bash"}}}"#)
        XCTAssertEqual(tracker.rememberedInput("toolu_D"), ["command", "run_in_background"])
    }

    /// An ended row goes `linger` after its end, with its activity; that is a change.
    func testAnEndedRowIsPrunedAfterLinger() {
        agentCall("toolu_A", input: #"{"subagent_type":"Explore","description":"Map the API"}"#)
        plainCall("toolu_C", parent: "toolu_A", at: 1)
        feed(#"{"sessionUpdate":"tool_call_update","toolCallId":"toolu_A","status":"completed","_meta":{"claudeCode":{"toolName":"Agent"}}}"#, at: 10)
        plainCall("x", at: 10 + BackgroundWork.linger - 1)
        XCTAssertEqual(tracker.items.map(\.id), ["toolu_A"], "still lingering")
        let changed = apply(#"{"sessionUpdate":"tool_call","toolCallId":"y","title":"Read a","kind":"read","status":"pending","rawInput":{},"_meta":{"claudeCode":{"toolName":"Read"}}}"#, at: 10 + BackgroundWork.linger)
        XCTAssertEqual(changed, [true, false], "the prune is the first update's change")
        XCTAssertTrue(tracker.items.isEmpty)
        XCTAssertNil(tracker.children["toolu_A"])
        XCTAssertEqual(tracker.callCount, 1, "only the in-flight call y")
    }

    func testADismissedRowGoesWithItsActivity() {
        agentCall("toolu_A", input: #"{"subagent_type":"Explore","description":"Map the API"}"#)
        plainCall("toolu_C", parent: "toolu_A", at: 1)
        tracker.dismiss("toolu_A")
        XCTAssertTrue(tracker.items.isEmpty)
        XCTAssertNil(tracker.children["toolu_A"])
        XCTAssertEqual(tracker.callCount, 0)
    }

    /// A subagent's call finishing changes only its activity — still a change.
    func testAChildFinishingIsAChange() {
        agentCall("toolu_A", input: #"{"subagent_type":"Explore","description":"Map the API"}"#)
        feed(#"{"sessionUpdate":"tool_call","toolCallId":"toolu_C","name":"Read","kind":"read","status":"pending","title":"Read a.swift","rawInput":{},"_meta":{"claudeCode":{"toolName":"Read","parentToolUseId":"toolu_A"}}}"#, at: 1)
        let changed = apply(#"{"sessionUpdate":"tool_call_update","toolCallId":"toolu_C","status":"completed","_meta":{"claudeCode":{"toolName":"Read","parentToolUseId":"toolu_A"}}}"#, at: 1)
        XCTAssertEqual(changed, [false, true])
        let idle = #"{"sessionUpdate":"tool_call_update","toolCallId":"toolu_A","_meta":{"claudeCode":{"toolName":"Agent"}}}"#
        XCTAssertEqual(apply(idle, at: 1), [false, false], "an update that changes nothing is no change")
    }

    /// The session going ends running foreground rows; background work is never ended for it (D8).
    /// Background rows never end by themselves, so the row count is capped: the oldest ended row
    /// goes first, then the oldest.
    func testRowsAreCappedEndedFirstThenOldest() {
        func launch(_ n: Int) {
            feed(#"{"sessionUpdate":"tool_call","toolCallId":"b\#(n)","title":"Bash","status":"pending","rawInput":{"command":"sleep \#(n)","run_in_background":true},"_meta":{"claudeCode":{"toolName":"Bash"}}}"#, at: Double(n))
        }
        for n in 0..<AcpBackgroundTracker.maxItems { launch(n) }
        XCTAssertEqual(tracker.items.count, AcpBackgroundTracker.maxItems)
        feed(#"{"sessionUpdate":"tool_call_update","toolCallId":"b5","status":"failed","_meta":{"claudeCode":{"toolName":"Bash"}}}"#, at: 100)
        launch(200)
        XCTAssertEqual(tracker.items.count, AcpBackgroundTracker.maxItems)
        XCTAssertNil(tracker.items.first { $0.id == "b5" }, "the ended row went first")
        XCTAssertNotNil(tracker.items.first { $0.id == "b0" })
        launch(201)
        XCTAssertEqual(tracker.items.count, AcpBackgroundTracker.maxItems)
        XCTAssertNil(tracker.items.first { $0.id == "b0" }, "then the oldest")
        XCTAssertNotNil(tracker.items.first { $0.id == "b201" })
        XCTAssertLessThanOrEqual(tracker.callCount, AcpBackgroundTracker.maxItems + 2, "the evicted rows' calls went too")
    }

    func testAbortStopsForegroundRowsOnly() {
        agentCall("toolu_A", input: #"{"subagent_type":"Explore","description":"Map the API"}"#)
        feed(#"{"sessionUpdate":"tool_call","toolCallId":"toolu_D","name":"Bash","title":"Terminal","kind":"execute","status":"pending","rawInput":{"command":"swift test","run_in_background":true},"_meta":{"claudeCode":{"toolName":"Bash"}}}"#)
        feed(#"{"sessionUpdate":"tool_call","toolCallId":"t1","title":"Read a","kind":"read","status":"pending","rawInput":{},"_meta":{"claudeCode":{"toolName":"Read"}}}"#)
        XCTAssertTrue(tracker.abort(now: t0.addingTimeInterval(5)))
        let a = tracker.items.first { $0.id == "toolu_A" }
        let d = tracker.items.first { $0.id == "toolu_D" }
        XCTAssertEqual(a?.outcome, .stopped)
        XCTAssertEqual(a?.endedAt, t0.addingTimeInterval(5))
        XCTAssertNil(d?.endedAt, "a background end is never inferred")
        XCTAssertNil(d?.outcome)
        XCTAssertEqual(tracker.callCount, 1, "only the open background row's call")
        XCTAssertFalse(tracker.abort(now: t0.addingTimeInterval(6)))
    }

    /// The launch call completing before its `async_launched` response still never ends the work.
    func testAnAsyncLaunchCompletedBeforeItsResponseIsNotEnded() {
        agentCall("toolu_B", input: #"{"subagent_type":"general-purpose","description":"Scan prior work"}"#)
        feed(#"{"sessionUpdate":"tool_call_update","toolCallId":"toolu_B","status":"completed","_meta":{"claudeCode":{"toolName":"Agent"}}}"#, at: 1)
        feed(#"{"sessionUpdate":"tool_call_update","toolCallId":"toolu_B","_meta":{"claudeCode":{"toolResponse":{"isAsync":true,"status":"async_launched","agentId":"a0000000000000000"},"toolName":"Agent"}}}"#, at: 1)
        let row = tracker.items.first
        XCTAssertNil(row?.endedAt)
        XCTAssertNil(row?.outcome)
        XCTAssertEqual(row?.background, true)
        XCTAssertEqual(row?.endReported, false)
        let later = t0.addingTimeInterval(60)
        XCTAssertEqual(BackgroundWork.visible(tracker.items, dismissed: [], now: later).count, 1)
    }
}
