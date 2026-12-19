import XCTest
@testable import AdmiralCore

/// `ChatTimeline`: what the Chat view draws, derived once per change of what it shows rather
/// than on every evaluation of its body.
final class ChatTimelineTests: XCTestCase {
    private let utc: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar
    }()

    private func tool(_ id: Int, _ ts: String) -> ChatItem {
        .tool(id: id, tool: ChatTool(id: "t\(id)", name: "Bash", title: "ls"), ts: ts)
    }

    /// The same items, day dividers and tool-run followers the view computed in its body.
    func testMatchesTheHelpersItReplaces() {
        let history: [ChatItem] = [
            .prompt(id: 1, text: "a", source: nil, ts: "2026-09-21T10:00:00.000Z"),
            tool(2, "2026-09-21T10:00:01.000Z"),
            tool(3, "2026-09-21T10:00:02.000Z"),
        ]
        let live: [ChatItem] = [
            tool(3, "2026-09-21T10:00:02.000Z"),
            tool(4, "2026-09-22T08:00:00.000Z"),
            tool(5, "2026-09-22T08:00:01.000Z"),
            .reply(id: 6, text: "b", ts: "2026-09-22T08:05:00Z"),
        ]
        let timeline = ChatTimeline(history: history, live: live, calendar: utc)
        let merged = ChatHistory.merged(history: history, live: live)
        let breaks = ChatHistory.dayBreaks(merged, calendar: utc)
        XCTAssertEqual(timeline.items, merged)
        XCTAssertEqual(timeline.dayBreaks, breaks)
        XCTAssertEqual(timeline.dayBreaks, [1, 4])
        XCTAssertEqual(timeline.toolFollowers, ChatHistory.toolRunFollowers(merged, dayBreaks: breaks))
        XCTAssertEqual(timeline.toolFollowers, [3, 5], "a day divider breaks the run at 4")
    }

    func testEmpty() {
        let timeline = ChatTimeline(history: [], live: [])
        XCTAssertTrue(timeline.items.isEmpty)
        XCTAssertTrue(timeline.dayBreaks.isEmpty)
        XCTAssertTrue(timeline.toolFollowers.isEmpty)
    }

    /// The memo builds a timeline only when what it shows changed: the same inputs hand back the
    /// kept one, a changed history or live window builds anew.
    func testMemoRebuildsOnlyOnChange() {
        let memo = ChatTimeline.Memo(calendar: utc)
        let live: [ChatItem] = [.prompt(id: 1, text: "a", source: nil, ts: "2026-09-21T10:00:00.000Z")]
        let first = memo.timeline(history: [], live: live)
        XCTAssertEqual(memo.builds, 1)
        XCTAssertEqual(memo.timeline(history: [], live: live), first)
        XCTAssertEqual(memo.builds, 1, "same inputs: kept")

        let grown = live + [.reply(id: 2, text: "b", ts: "2026-09-21T10:01:00.000Z")]
        XCTAssertEqual(memo.timeline(history: [], live: grown).items.map(\.id), [1, 2])
        XCTAssertEqual(memo.builds, 2, "a new live window: rebuilt")

        let older: [ChatItem] = [.notice(id: 0, text: "n", ts: "2026-09-20T09:00:00.000Z")]
        let paged = memo.timeline(history: older, live: grown)
        XCTAssertEqual(paged.items.map(\.id), [0, 1, 2])
        XCTAssertEqual(paged.dayBreaks, [0, 1])
        XCTAssertEqual(memo.builds, 3, "history paged in: rebuilt")
    }

    /// The Working row's hover names the last tool call, found once per conversation, not per draw.
    func testConversationKeepsItsLastToolAction() {
        XCTAssertNil(Conversation().lastToolAction)
        var conversation = Conversation(turns: [
            .user(id: "1", text: "go"),
            .tool(id: "2", name: "Bash", params: "ls", result: nil, state: .success),
            .tool(id: "3", name: "Read", params: "", result: nil, state: .success),
            .assistant(id: "4", markdown: "ok", model: nil),
        ])
        XCTAssertEqual(conversation.lastToolAction, "Read")
        conversation.turns.append(.tool(id: "5", name: "Edit", params: "a.swift", result: nil, state: .running))
        XCTAssertEqual(conversation.lastToolAction, "Edit · a.swift")
        conversation.turns = [.user(id: "6", text: "no tools")]
        XCTAssertNil(conversation.lastToolAction)
    }

    /// An append parses only the new item's time: the others are kept by id.
    func testAnAppendParsesOnlyTheNewItemsTime() {
        let memo = ChatTimeline.Memo(calendar: utc)
        var live: [ChatItem] = (1...5).map {
            .reply(id: $0, text: "r", ts: "2026-09-21T10:00:0\($0).000Z")
        }
        _ = memo.timeline(history: [], live: live)
        XCTAssertEqual(memo.parses, 5)
        live.append(.reply(id: 6, text: "r", ts: "2026-09-22T10:00:00.000Z"))
        let grown = memo.timeline(history: [], live: live)
        XCTAssertEqual(memo.parses, 6, "one more parse, for the new item")
        XCTAssertEqual(grown.dayBreaks, [1, 6], "the cached times still place the dividers")
        XCTAssertEqual(grown.dayBreaks, ChatHistory.dayBreaks(grown.items, calendar: utc))
    }
}
