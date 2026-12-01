import XCTest
@testable import AdmiralCore

/// "Show tool calls in the conversation" off: each run of tool calls and hook notices between
/// messages is one row; on, every item is its own row, as before.
final class ChatRowsTests: XCTestCase {
    private func ts(_ m: Int) -> String { String(format: "2026-09-21T10:%02d:00.000Z", m) }
    private func tool(_ id: Int, _ status: ChatTool.Status = .completed) -> ChatItem {
        .tool(id: id, tool: ChatTool(id: "t\(id)", name: "Bash", title: "ls", status: status), ts: ts(id))
    }
    private func hook(_ id: Int) -> ChatItem { .hook(id: id, text: "PreToolUse:Bash says: hi", ts: ts(id)) }
    private func reply(_ id: Int) -> ChatItem { .reply(id: id, text: "r", ts: ts(id)) }
    private func shape(_ rows: [ChatRow]) -> [String] {
        rows.map { row in
            switch row {
            case let .item(item): "item \(item.id)"
            case let .activity(id, items): "run \(id): \(items.map(\.id))"
            }
        }
    }

    func testOnShowsEveryItemAsItIs() {
        let items = [reply(1), tool(2), hook(3), reply(4)]
        XCTAssertEqual(ChatRows.build(items, showActivity: true), items.map(ChatRow.item))
    }

    func testOffFoldsEachRunBetweenMessages() {
        let items = [reply(1), tool(2), hook(3), tool(4), reply(5), tool(6)]
        XCTAssertEqual(shape(ChatRows.build(items, showActivity: false)),
                       ["item 1", "run 2: [2, 3, 4]", "item 5", "run 6: [6]"])
    }

    func testANoticeOrACardEndsARun() {
        let items = [tool(1), .notice(id: 2, text: "Interrupted", ts: ts(2)),
                     tool(3), .needs(id: 4, text: "Run rm", ts: ts(4), open: true), tool(5)]
        XCTAssertEqual(shape(ChatRows.build(items, showActivity: false)),
                       ["run 1: [1]", "item 2", "run 3: [3]", "item 4", "run 5: [5]"])
    }

    func testADayBreakStartsANewRun() {
        let items = [tool(1), tool(2), tool(3)]
        XCTAssertEqual(shape(ChatRows.build(items, showActivity: false, dayBreaks: [1, 3])),
                       ["run 1: [1, 2]", "run 3: [3]"])
    }

    func testSummary() {
        XCTAssertEqual(ChatRows.summary([tool(1)]), "1 tool call")
        XCTAssertEqual(ChatRows.summary([hook(1), hook(2)]), "2 hook notices")
        XCTAssertEqual(ChatRows.summary([tool(1), tool(2, .failed), hook(3), tool(4, .running)]),
                       "3 tool calls · 1 hook notice · 1 failed · 1 running")
    }

    func testShowToolCallsDefaultsOn() throws {
        let suite = "chatrows-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        XCTAssertTrue(ChatRows.showToolCalls(in: defaults))
        defaults.set(false, forKey: ChatRows.showToolCallsKey)
        XCTAssertFalse(ChatRows.showToolCalls(in: defaults))
    }

    func testFullWidthDefaultsOff() throws {
        let suite = "chatrows-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        XCTAssertEqual(ChatRows.fullWidthKey, "admiral.chat.fullWidth")
        XCTAssertFalse(ChatRows.fullWidth(in: defaults))
        defaults.set(true, forKey: ChatRows.fullWidthKey)
        XCTAssertTrue(ChatRows.fullWidth(in: defaults))
    }
}
