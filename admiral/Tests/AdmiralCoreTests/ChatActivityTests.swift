import XCTest
@testable import AdmiralCore

/// The Activity panel's list: every tool call (status, duration, output) and every hook notice,
/// newest first, from a claude transcript or an ACP mirror alike.
final class ChatActivityTests: XCTestCase {
    private func ts(_ second: Int) -> String { String(format: "2026-09-21T10:00:%02d.000Z", second) }
    private func json(_ obj: [String: Any]) -> String {
        String(decoding: try! JSONSerialization.data(withJSONObject: obj), as: UTF8.self)
    }
    private func user(_ content: Any, _ s: Int, extra: [String: Any] = [:]) -> String {
        json(["type": "user", "timestamp": ts(s), "message": ["role": "user", "content": content]]
            .merging(extra) { $1 })
    }
    private func assistant(_ blocks: [[String: Any]], _ s: Int) -> String {
        json(["type": "assistant", "timestamp": ts(s), "message": ["role": "assistant", "content": blocks]])
    }
    private func toolUse(_ id: String, _ command: String = "ls") -> [String: Any] {
        ["type": "tool_use", "id": id, "name": "Bash", "input": ["command": command]]
    }
    private func entries(_ lines: [String]) -> [ActivityEntry] {
        ChatActivity.entries(ChatHistory.transcriptEvents(lines: lines, firstLine: 1, tools: true))
    }

    /// A claude transcript line may hold text and a tool_use together; the call still lists.
    func testToolsAndHooksNewestFirstWithDurations() throws {
        let all = entries([
            user("go", 0),
            assistant([["type": "text", "text": "Looking."], toolUse("t1", "make")], 1),
            user([["type": "tool_result", "tool_use_id": "t1", "content": "ok"]], 4),
            user("Stop hook feedback:\nUncommitted changes.", 5, extra: ["isMeta": true]),
            assistant([toolUse("t2")], 6),
        ])
        XCTAssertEqual(all.map(\.id), ["t2", "hook-4", "t1"])
        guard case let .tool(t1) = all[2].kind, case let .hook(text) = all[1].kind else {
            return XCTFail("\(all)")
        }
        XCTAssertEqual(t1.status, .completed)
        XCTAssertEqual(t1.endedTS, ts(4))
        XCTAssertEqual(text, "Stop hook: Uncommitted changes.")
        let now = try XCTUnwrap(ChatHistory.date(ts(10)))
        XCTAssertEqual(ChatActivity.duration(all[2], now: now), 3, "start to result")
        XCTAssertEqual(ChatActivity.duration(all[0], now: now), 4, "still running: so far")
        XCTAssertNil(ChatActivity.duration(all[1], now: now), "a notice has none")
    }

    func testNothingBeforeTheLastClear() {
        let all = entries([
            assistant([toolUse("t0")], 0),
            user("<local-command-stdout>Conversation cleared</local-command-stdout>", 1,
                 extra: [ChatHistory.clearedField: true]),
            assistant([toolUse("t1")], 2),
        ])
        XCTAssertEqual(all.map(\.id), ["t1"])
    }

    func testKeepsTheNewestEntriesOnly() {
        let lines = (0..<(ChatActivity.limit + 5)).map { assistant([toolUse("t\($0)")], 1) }
        let all = entries(lines)
        XCTAssertEqual(all.count, ChatActivity.limit)
        XCTAssertEqual(all.first?.id, "t\(ChatActivity.limit + 4)")
    }

    func testReadsAFile() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("act-\(UUID().uuidString).jsonl")
        defer { try? FileManager.default.removeItem(at: url) }
        let text = [assistant([toolUse("t1")], 0)].joined(separator: "\n") + "\n"
        try text.write(to: url, atomically: true, encoding: .utf8)
        XCTAssertEqual(ChatActivity.read(transcriptPath: url.path).map(\.id), ["t1"])
        XCTAssertEqual(ChatActivity.read(transcriptPath: url.path + ".missing"), [])
    }

    func testDurationLabels() {
        XCTAssertEqual(ChatActivity.durationLabel(0.4), "0.4s")
        XCTAssertEqual(ChatActivity.durationLabel(3), "3.0s")
        XCTAssertEqual(ChatActivity.durationLabel(42.7), "42s")
        XCTAssertEqual(ChatActivity.durationLabel(185), "3m 05s")
        XCTAssertEqual(ChatActivity.durationLabel(3720), "1h 02m")
    }
}
