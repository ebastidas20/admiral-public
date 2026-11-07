import XCTest
@testable import AdmiralCore

/// A claude transcript's subagents and background commands, start to end, with the tokens
/// claude reports — the F5 shapes.
final class TranscriptBackgroundFolderTests: XCTestCase {
    private var dir: URL!
    private var path: String { dir.appendingPathComponent("s1.jsonl").path }

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("bg-fold-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: dir) }

    private func toolUse(_ id: String, _ name: String, _ input: String, at ts: String) -> String {
        #"{"type":"assistant","timestamp":"\#(ts)","message":{"role":"assistant","content":[{"type":"tool_use","id":"\#(id)","name":"\#(name)","input":\#(input)}]}}"#
    }
    private func result(_ id: String, _ toolUseResult: String, text: String = "ok", error: Bool = false, at ts: String) -> String {
        #"{"type":"user","timestamp":"\#(ts)","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"\#(id)","content":"\#(text)","is_error":\#(error)}]},"toolUseResult":\#(toolUseResult)}"#
    }
    private func notification(_ body: String, at ts: String) -> String {
        let text = "<task-notification>\n\(body)\n</task-notification>".replacingOccurrences(of: "\n", with: "\\n")
        return #"{"type":"user","timestamp":"\#(ts)","message":{"role":"user","content":"\#(text)"}}"#
    }
    private func fold(_ lines: [String]) -> TranscriptBackgroundFolder {
        var folder = TranscriptBackgroundFolder(transcriptPath: path)
        folder.fold(Data(lines.map { $0 + "\n" }.joined().utf8))
        return folder
    }
    private func date(_ iso: String) -> Date { ChatHistory.date(iso)! }

    func testAForegroundSubagentEndsWithItsResultAndTokens() {
        let folder = fold([
            toolUse("toolu_A", "Agent", #"{"description":"Map the API","subagent_type":"Explore","prompt":"p"}"#,
                    at: "2026-11-05T10:00:00.000Z"),
            result("toolu_A", #"{"status":"completed","agentId":"a1","totalTokens":39960,"totalToolUseCount":8,"totalDurationMs":21208}"#,
                   at: "2026-11-05T10:00:21.000Z"),
        ])
        let row = folder.items.first
        XCTAssertEqual(row?.title, "Map the API")
        XCTAssertEqual(row?.detail, "Explore")
        XCTAssertEqual(row?.startedAt, date("2026-11-05T10:00:00.000Z"))
        XCTAssertEqual(row?.endedAt, date("2026-11-05T10:00:21.000Z"))
        XCTAssertEqual(row?.outcome, .done)
        XCTAssertEqual(row?.tokens, 39960)
        XCTAssertEqual(row?.toolUses, 8)
        XCTAssertEqual(row?.activity, .sidechain(dir: dir.appendingPathComponent("s1/subagents").path, agentID: "a1"))
    }

    /// An async subagent launches, runs on, and ends with its notification, which carries its tokens.
    func testAnAsyncSubagentEndsWithItsNotification() {
        let launched = fold([
            toolUse("toolu_B", "Agent", #"{"description":"Scan prior work","run_in_background":true}"#, at: "2026-11-05T10:00:00.000Z"),
            result("toolu_B", #"{"isAsync":true,"status":"async_launched","agentId":"a2","outputFile":"/x"}"#, at: "2026-11-05T10:00:01.000Z"),
        ])
        XCTAssertEqual(launched.items.first?.background, true)
        XCTAssertTrue(launched.items.first?.endReported == true, "claude reports a background task's end")
        XCTAssertNil(launched.items.first?.endedAt)
        var folder = launched
        folder.fold(Data((notification("""
        <task-id>a2</task-id>
        <tool-use-id>toolu_B</tool-use-id>
        <status>completed</status>
        <summary>Agent Scan prior work completed</summary>
        <usage><subagent_tokens>72306</subagent_tokens><tool_uses>7</tool_uses><duration_ms>76665</duration_ms></usage>
        """, at: "2026-11-05T10:01:17.000Z") + "\n").utf8))
        XCTAssertEqual(folder.items.first?.outcome, .done)
        XCTAssertEqual(folder.items.first?.tokens, 72306)
        XCTAssertEqual(folder.items.first?.toolUses, 7)
    }

    func testABackgroundCommandKnowsItsOutputFileAndEndsByTaskID() {
        let folder = fold([
            toolUse("toolu_D", "Bash", #"{"command":"swift test","description":"Run the tests","run_in_background":true}"#,
                    at: "2026-11-05T10:00:00.000Z"),
            result("toolu_D", #"{"stdout":"","stderr":"","interrupted":false,"isImage":false,"backgroundTaskId":"b1"}"#,
                   text: "Command running in background with ID: b1. Output is being written to: /tmp/t/b1.output",
                   at: "2026-11-05T10:00:00.500Z"),
            notification("<task-id>b1</task-id>\n<status>failed</status>\n<summary>Background command failed</summary>",
                         at: "2026-11-05T10:02:00.000Z"),
        ])
        XCTAssertEqual(folder.items.map(\.title), ["Run the tests"])
        XCTAssertEqual(folder.items.first?.taskID, "b1")
        XCTAssertEqual(folder.items.first?.activity, .macFile("/tmp/t/b1.output"))
        XCTAssertEqual(folder.items.first?.outcome, .failed)
    }

    /// A foreground command, a sidechain line, and a TaskStop's own call are no rows; the stop ends its task.
    func testOnlyBackgroundWorkIsARowAndATaskStopEndsIt() {
        let folder = fold([
            toolUse("toolu_F", "Bash", #"{"command":"ls"}"#, at: "2026-11-05T10:00:00.000Z"),
            #"{"type":"assistant","isSidechain":true,"timestamp":"2026-11-05T10:00:00.000Z","message":{"content":[{"type":"tool_use","id":"toolu_X","name":"Agent","input":{}}]}}"#,
            toolUse("toolu_M", "Monitor", #"{"description":"watch the deploy","command":"tail -F log","timeout_ms":60000}"#,
                    at: "2026-11-05T10:00:00.000Z"),
            result("toolu_M", #"{"taskId":"m1","timeoutMs":60000,"persistent":false}"#, at: "2026-11-05T10:00:00.100Z"),
            toolUse("toolu_S", "TaskStop", #"{"task_id":"m1"}"#, at: "2026-11-05T10:00:30.000Z"),
            result("toolu_S", #"{"message":"stopped"}"#, at: "2026-11-05T10:00:30.100Z"),
        ])
        XCTAssertEqual(folder.items.map(\.id), ["toolu_M"])
        XCTAssertEqual(folder.items.first?.expiresAt, date("2026-11-05T10:01:00.000Z"))
        XCTAssertEqual(folder.items.first?.outcome, .stopped)
    }

    /// Each read folds only what was appended, whole lines only.
    func testReadFoldsAppendedWholeLinesOnly() throws {
        let start = toolUse("toolu_A", "Agent", #"{"description":"Map the API"}"#, at: "2026-11-05T10:00:00.000Z")
        let end = result("toolu_A", #"{"status":"completed","totalTokens":10}"#, at: "2026-11-05T10:00:05.000Z")
        try Data((start + "\n" + end.prefix(20)).utf8).write(to: URL(fileURLWithPath: path))
        var folder = TranscriptBackgroundFolder(transcriptPath: path)
        folder.read(path: path)
        XCTAssertEqual(folder.items.count, 1)
        XCTAssertNil(folder.items.first?.endedAt, "a half-written line waits")
        XCTAssertEqual(folder.offset, UInt64(start.utf8.count + 1))
        try Data((start + "\n" + end + "\n").utf8).write(to: URL(fileURLWithPath: path))
        folder.read(path: path)
        XCTAssertEqual(folder.items.first?.tokens, 10)
    }

    /// A running foreground subagent's transcript is found by its `.meta.json`'s `toolUseId`.
    func testASubagentTranscriptIsFoundByItsIDOrItsToolUse() throws {
        let subagents = dir.appendingPathComponent("s1/subagents")
        try FileManager.default.createDirectory(at: subagents, withIntermediateDirectories: true)
        try Data("{}\n".utf8).write(to: subagents.appendingPathComponent("agent-a9.jsonl"))
        try Data(#"{"agentType":"Explore","toolUseId":"toolu_A"}"#.utf8).write(to: subagents.appendingPathComponent("agent-a9.meta.json"))
        let expected = subagents.appendingPathComponent("agent-a9.jsonl").path
        XCTAssertEqual(SubagentTranscript.path(in: subagents.path, agentID: "a9", toolUseID: "x"), expected)
        XCTAssertEqual(SubagentTranscript.path(in: subagents.path, agentID: nil, toolUseID: "toolu_A"), expected)
        XCTAssertNil(SubagentTranscript.path(in: subagents.path, agentID: nil, toolUseID: "toolu_Z"))
    }

    // MARK: - Bounds and reads (Task 6's lessons)

    private func write(_ lines: [String]) throws {
        try Data(lines.map { $0 + "\n" }.joined().utf8).write(to: URL(fileURLWithPath: path))
    }
    private func agent(_ n: Int) -> [String] {
        [toolUse("toolu_\(n)", "Agent", #"{"description":"Job \#(n)"}"#, at: "2026-11-05T10:00:00.000Z"),
         result("toolu_\(n)", #"{"status":"completed","totalTokens":1}"#, at: "2026-11-05T10:00:01.000Z")]
    }

    func testFoldReportsWhetherARowChanged() {
        var folder = TranscriptBackgroundFolder(transcriptPath: path)
        XCTAssertTrue(folder.fold(Data((agent(1)[0] + "\n").utf8)))
        XCTAssertFalse(folder.fold(Data((#"{"type":"user","message":{"content":"hello"}}"# + "\n").utf8)))
    }

    func testPruneDropsRowsEndedLongAgoAndExpiredMonitors() {
        var folder = fold(agent(1) + [
            toolUse("toolu_M", "Monitor", #"{"description":"w","timeout_ms":5000}"#, at: "2026-11-05T10:00:00.000Z"),
            toolUse("toolu_R", "Agent", #"{"description":"running"}"#, at: "2026-11-05T10:00:00.000Z"),
        ])
        XCTAssertFalse(folder.prune(now: date("2026-11-05T10:00:03.000Z")), "lingering, running, or not yet expired")
        XCTAssertTrue(folder.prune(now: date("2026-11-05T10:00:30.000Z")))
        XCTAssertEqual(folder.items.map(\.id), ["toolu_R"])
    }

    func testRowsAreBoundedAndEndedOnesGoFirst() {
        var lines = [toolUse("toolu_keep", "Agent", #"{"description":"running"}"#, at: "2026-11-05T10:00:00.000Z")]
        for n in 0..<(TranscriptBackgroundFolder.maxItems + 20) { lines += agent(n) }
        let folder = fold(lines)
        XCTAssertEqual(folder.items.count, TranscriptBackgroundFolder.maxItems)
        XCTAssertTrue(folder.items.contains { $0.id == "toolu_keep" }, "a running row outlives ended ones")
    }

    func testAShrunkFileStartsOver() throws {
        try write(agent(1) + agent(2))
        var folder = TranscriptBackgroundFolder(transcriptPath: path)
        folder.read(path: path)
        XCTAssertEqual(folder.items.count, 2)
        try write(agent(3))
        XCTAssertTrue(folder.read(path: path))
        XCTAssertEqual(folder.items.map(\.id), ["toolu_3"])
    }

    func testALongFirstReadStartsAtALineInsideTheWindow() throws {
        let filler = #"{"type":"user","message":{"content":"\#(String(repeating: "x", count: 1000))"}}"#
        let old = agent(1)
        let tail = agent(2)
        let padding = Array(repeating: filler, count: Int(TranscriptBackgroundFolder.initialWindow) / 1000 + 5)
        try write(old + padding + tail)
        var folder = TranscriptBackgroundFolder(transcriptPath: path)
        folder.read(path: path)
        XCTAssertEqual(folder.items.map(\.id), ["toolu_2"], "the old start is outside the last 4 MB")
        let size = (try FileManager.default.attributesOfItem(atPath: path))[.size] as? UInt64
        XCTAssertEqual(folder.offset, size)
    }

    func testAnUnsafeSubagentIDIsNoPathAndNoSidechain() throws {
        let subagents = dir.appendingPathComponent("s1/subagents")
        try FileManager.default.createDirectory(at: subagents, withIntermediateDirectories: true)
        try Data("{}\n".utf8).write(to: dir.appendingPathComponent("s1/x.jsonl"))
        try Data("{}\n".utf8).write(to: subagents.appendingPathComponent("agent-a9.jsonl"))
        for bad in ["../x", "a/b", "..", ""] {
            XCTAssertNil(SubagentTranscript.path(in: subagents.path, agentID: bad, toolUseID: "t"), bad)
        }
        XCTAssertEqual(SubagentTranscript.path(in: subagents.path, agentID: "a9", toolUseID: "t"),
                       subagents.appendingPathComponent("agent-a9.jsonl").path)
        let folder = fold([
            toolUse("toolu_A", "Agent", #"{"description":"d"}"#, at: "2026-11-05T10:00:00.000Z"),
            result("toolu_A", #"{"status":"completed","agentId":"../x"}"#, at: "2026-11-05T10:00:01.000Z"),
        ])
        XCTAssertEqual(folder.items.first?.activity, .sidechain(dir: subagents.path, agentID: nil))
        XCTAssertNil(folder.items.first?.taskID)
    }

    func testAppendingThroughASecondHandleContinuesFromTheOffset() throws {
        let start = toolUse("toolu_A", "Agent", #"{"description":"Map"}"#, at: "2026-11-05T10:00:00.000Z")
        let end = result("toolu_A", #"{"status":"completed","totalTokens":10}"#, at: "2026-11-05T10:00:05.000Z")
        try Data((start + "\n" + end.prefix(20)).utf8).write(to: URL(fileURLWithPath: path))
        var folder = TranscriptBackgroundFolder(transcriptPath: path)
        folder.read(path: path)
        let writer = try FileHandle(forWritingTo: URL(fileURLWithPath: path))
        try writer.seekToEnd()
        try writer.write(contentsOf: Data((end.dropFirst(20) + "\n").utf8))
        try writer.close()
        XCTAssertTrue(folder.read(path: path))
        XCTAssertEqual(folder.items.first?.tokens, 10)
        XCTAssertFalse(folder.read(path: path), "nothing new")
    }

    func testTheOldestPendingStopGoesAtTheCap() {
        func stop(_ n: Int, _ task: String) -> String {
            toolUse("toolu_S\(n)", "TaskStop", #"{"task_id":"\#(task)"}"#, at: "2026-11-05T10:00:01.000Z")
        }
        var lines = [toolUse("toolu_M", "Monitor", #"{"description":"w"}"#, at: "2026-11-05T10:00:00.000Z"),
                     result("toolu_M", #"{"taskId":"m1"}"#, at: "2026-11-05T10:00:00.100Z"),
                     stop(0, "zz"), stop(1, "m1")]
        for n in 2...16 { lines.append(stop(n, "zz")) }
        lines.append(result("toolu_S1", #"{}"#, at: "2026-11-05T10:00:04.000Z"))
        XCTAssertEqual(fold(lines).items.first?.outcome, .stopped, "only the oldest stop was evicted")
    }

    func testAWindowWithNoNewlineAdvancesToTheEnd() throws {
        let blob = String(repeating: "x", count: Int(TranscriptBackgroundFolder.initialWindow) + 10)
        try Data(blob.utf8).write(to: URL(fileURLWithPath: path))
        var folder = TranscriptBackgroundFolder(transcriptPath: path)
        folder.read(path: path)
        XCTAssertEqual(folder.offset, UInt64(blob.utf8.count))
    }
}
