import XCTest
@testable import AdmiralCore

/// The per-line costs on an ACP tab's traffic: the log cut, the stdout line split, the chat
/// stamp, and the edit tracker's memory.
final class AcpSmallCostsTests: XCTestCase {
    func testLoggableCutsBeforeMaskingAndStillMasks() {
        let token = #"{"Authorization":"Bearer sekrit"} "#
        let huge = token + String(repeating: "x", count: 1_000_000)
        let out = JSONRPCConnection.loggable(huge)
        XCTAssertFalse(out.contains("sekrit"))
        XCTAssertTrue(out.hasSuffix("\u{2026}"))
        XCTAssertLessThanOrEqual(out.count, JSONRPCConnection.traceLimit + 1)
        XCTAssertEqual(JSONRPCConnection.loggable(token), #"{"Authorization":"Bearer ***"} "#, "short: no ellipsis")
        // A token the cut splits is masked by what is left of it.
        let split = String(repeating: "y", count: JSONRPCConnection.traceLimit - 10) + "Bearer abcdefghijklmnop"
        XCTAssertFalse(JSONRPCConnection.loggable(split).contains("abc"))
    }

    func testLineBufferSplitsAChunkOfManyLinesAndKeepsTheRest() {
        let buffer = ProcessAcpTransport.LineBuffer()
        let chunk = (0..<10_000).map { "{\"n\":\($0)}" }.joined(separator: "\n") + "\r\n{\"par"
        let lines = buffer.append(Data(chunk.utf8))
        XCTAssertEqual(lines.count, 10_000)
        XCTAssertEqual(lines.last, "{\"n\":9999}", "CR dropped")
        XCTAssertEqual(buffer.append(Data("tial\":1}\n".utf8)), ["{\"partial\":1}"])
        XCTAssertEqual(buffer.append(Data("tail".utf8)), [])
        XCTAssertEqual(buffer.flush(), "tail")
    }

    @MainActor
    func testChatTimestampKeepsMilliseconds() {
        let date = Date(timeIntervalSince1970: 1_700_000_000.123)
        XCTAssertEqual(SessionManager.acpChatTimestamp(date), "2023-11-14T22:13:20.123Z")
        XCTAssertEqual(SessionManager.acpChatTimestamp(date), SessionManager.acpChatTimestamp(date))
    }

    func testEditTrackerForgetsFinishedCalls() async {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("edits-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: base) }
        let adapter = AcpHookAdapter(base: base, token: "t", sessionID: "s", cwd: "/w", runner: NoGit())
        for n in 0..<50 {
            await adapter.onToolCall(.toolCall(id: "r\(n)", title: "Read", kind: "read", status: "pending",
                                               rawInput: nil, locations: []))
            await adapter.onToolCall(.toolCallUpdate(id: "r\(n)", status: "completed", content: nil, locations: []))
            await adapter.onToolCall(.toolCall(id: "e\(n)", title: "Edit", kind: "edit", status: "completed",
                                               rawInput: nil, locations: ["/w/f\(n)"]))
            await adapter.onToolCall(.toolCallUpdate(id: "x\(n)", status: "failed", content: nil, locations: []))
        }
        XCTAssertEqual(adapter.trackedToolCalls, 0, "reads, edits and failures are all done")
        await adapter.onToolCall(.toolCall(id: "open", title: "Run", kind: "execute", status: "in_progress",
                                           rawInput: nil, locations: []))
        XCTAssertEqual(adapter.trackedToolCalls, 1, "a running call is kept")
    }

    private struct NoGit: CommandRunner {
        func run(_ argv: [String], cwd: String?, timeout: TimeInterval) -> (code: Int32, stdout: String)? { (1, "") }
    }
}
