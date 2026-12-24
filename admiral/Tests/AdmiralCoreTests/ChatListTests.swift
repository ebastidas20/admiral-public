import XCTest
@testable import AdmiralCore

/// `ChatList`: the Chat table's flat rows, what changes between builds, the reader's place, and
/// `ChatListHeights`, the measured-once heights.
final class ChatListTests: XCTestCase {
    private let ts = "2026-12-01T10:00:00.000Z"

    private func reply(_ id: Int, _ text: String = "hi") -> ChatItem { .reply(id: id, text: text, ts: ts) }
    private func tool(_ id: Int) -> ChatItem {
        .tool(id: id, tool: ChatTool(id: "t\(id)", name: "Bash", title: "ls", status: .completed, detail: .none),
              ts: ts)
    }

    private func rows(_ items: [ChatItem], showActivity: Bool = true, header: Bool = false,
                      openRuns: Set<Int> = [], working: ChatList.Input.Working? = nil) -> [ChatListRow] {
        let timeline = ChatTimeline(history: [], live: items, options: .init(showActivity: showActivity))
        return ChatList.rows(.init(timeline: timeline, header: header, openRuns: openRuns, working: working))
    }

    // MARK: - Rows

    func testRowsAreFlatWithTheColumnsSpacingInsideThem() {
        let built = rows([.prompt(id: 1, text: "q", source: nil, ts: ts), reply(2), tool(3), tool(4)],
                         header: true, working: .init(since: ts, liveOutput: nil))
        XCTAssertEqual(built.map(\.id), [.header, .day(1), .row(1), .row(2), .row(3), .row(4), .working, .end])
        XCTAssertEqual(built.map(\.gap), [22, 18, 18, 18, 18, 4, 18, 22],
                       "the first row takes the top padding; a tool after a tool sits tight; the end is the bottom")
        XCTAssertEqual(built.last?.fixedHeight, 22)
    }

    func testAnOpenRunListsItsItemsAsRowsAfterIt() {
        let items = [reply(1), tool(2), tool(3), reply(4)]
        XCTAssertEqual(rows(items, showActivity: false).map(\.id), [.day(1), .row(1), .row(2), .row(4), .end])
        let open = rows(items, showActivity: false, openRuns: [2])
        XCTAssertEqual(open.map(\.id), [.day(1), .row(1), .row(2), .runItem(2), .runItem(3), .row(4), .end])
        XCTAssertEqual(open[2].content, .run(id: 2, items: [tool(2), tool(3)], open: true))
        XCTAssertEqual(open[4].gap, 4, "the second call of the run continues the first")
    }

    // MARK: - Diff

    func testAppendingAndPrependingAreInsertsAndAStreamingRowIsAChange() {
        let old = rows([reply(5), reply(6)])
        let appended = rows([reply(5), reply(6, "longer"), reply(7)])
        let diff = ChatList.diff(old: old, new: appended)
        XCTAssertEqual(diff.inserted, [3])
        XCTAssertEqual(diff.changed, [2])
        XCTAssertTrue(diff.removed.isEmpty)
        XCTAssertFalse(diff.reloadAll)

        let page = rows([reply(3), reply(4), reply(5), reply(6)])
        let prepended = ChatList.diff(old: old, new: page)
        // The day divider moves to the new first row: the old one is removed, the new one inserted.
        XCTAssertEqual(prepended.removed, [0])
        XCTAssertEqual(prepended.inserted, [0, 1, 2])
        XCTAssertTrue(prepended.changed.isEmpty, "the top padding went with the divider; row 5 is as it was")
    }

    func testNoChangeIsAnEmptyDiffAndADroppedPageIsRemovals() {
        let built = rows([reply(1), reply(2), reply(3)])
        XCTAssertTrue(ChatList.diff(old: built, new: built).isEmpty)
        let dropped = ChatList.diff(old: built, new: rows([reply(3)]))
        XCTAssertEqual(dropped.removed, [0, 1, 2], "the old day divider, rows 1 and 2")
        XCTAssertEqual(dropped.inserted, [0])
    }

    func testReorderedOrRepeatedIdsReloadEverything() {
        let a = ChatListRow(id: .row(1), content: .item(reply(1)), gap: 18)
        let b = ChatListRow(id: .row(2), content: .item(reply(2)), gap: 18)
        XCTAssertTrue(ChatList.diff(old: [a, b], new: [b, a]).reloadAll)
        XCTAssertTrue(ChatList.diff(old: [a], new: [a, a]).reloadAll)
    }

    // MARK: - Anchor

    func testTheAnchorIsTheRowsInTheViewport() {
        let ids: [ChatListRow.ID] = [.row(1), .row(2), .row(3), .row(4)]
        let heights = [100.0, 100, 100, 100]
        let anchor = ChatList.Anchor.capture(ids: ids, heights: heights, viewportTop: 150, viewportHeight: 120)
        // The middle (210) is in row 3: it comes first, then row 2.
        XCTAssertEqual(anchor?.rows, [.init(id: .row(3), offset: 50), .init(id: .row(2), offset: -50)])
        XCTAssertEqual(ChatList.Anchor.capture(ids: ids, heights: heights, viewportTop: 100,
                                               viewportHeight: 50)?.rows.map(\.id), [.row(2)],
                       "a row ending exactly at the top is above it")
        XCTAssertNil(ChatList.Anchor.capture(ids: ids, heights: heights, viewportTop: 500, viewportHeight: 100))
    }

    func testRestoringTheAnchorKeepsTheReaderOnTheirRowThroughChangesAboveIt() {
        let anchor = ChatList.Anchor(rows: [.init(id: .row(2), offset: -50)])
        // A page of 250 pt prepended, and row 1 measured 30 pt taller than its estimate.
        let ids: [ChatListRow.ID] = [.row(-1), .row(0), .row(1), .row(2), .row(3)]
        let top = anchor.viewportTop(ids: ids, heights: [150, 100, 130, 100, 100])
        XCTAssertEqual(top, 430, "row 2 starts at 380 and the reader was 50 pt into it")
        XCTAssertNil(anchor.viewportTop(ids: [.row(1)], heights: [100]), "the row is gone: keep the viewport")
    }

    /// What the probe caught: at the top of the chat the first row in view is the day divider, and a
    /// page prepended on the same day takes the divider away (it moves above the new first row). The
    /// reader is kept on the next row in view instead of staying at the old offset.
    func testAPrependThatRemovesTheTopRowStillKeepsTheReader() {
        let before = rows([reply(5), reply(6)])
        let heights = before.map { $0.fixedHeight ?? 100 }   // day(5) 0..<100, row 5 100..<200, …
        let anchor = ChatList.Anchor.capture(ids: before.map(\.id), heights: heights, viewportTop: 40,
                                             viewportHeight: 300)
        XCTAssertEqual(anchor?.rows.first?.id, .row(5), "the row at the middle first")
        XCTAssertTrue(anchor?.rows.contains { $0.id == .day(5) } == true, "the divider cut by the top edge too")
        let after = rows([reply(3), reply(4), reply(5), reply(6)])
        XCTAssertFalse(after.map(\.id).contains(.day(5)))
        let top = anchor?.viewportTop(ids: after.map(\.id), heights: after.map { $0.fixedHeight ?? 100 })
        // Row 5 was 60 pt below the viewport's top; it is now at 300 (day 3, rows 3 and 4 above).
        XCTAssertEqual(top, 240)
    }

    /// The probe's old expectation, "the old offset plus the document's growth", holds only while
    /// every change is above the reader. A page of 300 pt lands above them while a row below them,
    /// measured meanwhile, comes in 43 pt shorter than its estimate: the document grows 257 pt, but
    /// the reader, kept on their row, moves 300 — what they read stays on screen.
    func testAChangeBelowTheReaderMovesTheDocumentButNotThem() {
        let ids: [ChatListRow.ID] = [.row(1), .row(2), .row(3), .row(4)]
        let before = [100.0, 100, 100, 143]
        let anchor = ChatList.Anchor.capture(ids: ids, heights: before, viewportTop: 150, viewportHeight: 100)
        XCTAssertEqual(anchor?.rows.first?.id, .row(3), "the middle (200) is the top of row 3")
        let after: [Double] = [300] + [100, 100, 100, 100]
        let top = anchor?.viewportTop(ids: [.row(0)] + ids, heights: after)
        XCTAssertEqual(top, 450, "row 3 was 50 pt below the top; it is now at 500")
        let growth = after.reduce(0, +) - before.reduce(0, +)
        XCTAssertEqual(growth, 257)
        XCTAssertNotEqual(top, 150 + growth)
    }

    func testAtTheBottomAndNearTheTop() {
        XCTAssertTrue(ChatList.atBottom(top: 960, bottomTop: 1000))
        XCTAssertFalse(ChatList.atBottom(top: 959, bottomTop: 1000))
        XCTAssertTrue(ChatList.nearTop(top: 1000, viewport: 800))
        XCTAssertFalse(ChatList.nearTop(top: 1300, viewport: 800))
        XCTAssertTrue(ChatList.nearTop(top: 50, viewport: 0))
    }

    // MARK: - Heights

    func testAHeightHoldsForItsContentOnlyAndAKeyChangeForgetsThemAll() {
        var heights = ChatListHeights()
        let key = ChatListHeights.Key(width: 700, options: .init())
        XCTAssertTrue(heights.use(key))
        XCTAssertFalse(heights.use(key), "the same key keeps them")
        let row = ChatListRow(id: .row(1), content: .item(reply(1, "a")), gap: 18)
        XCTAssertTrue(heights.needsMeasure(row))
        XCTAssertTrue(heights.record(row, height: 60))
        XCTAssertEqual(heights.height(of: row), 60)
        XCTAssertFalse(heights.record(row, height: 60), "the same height is no change")
        let streamed = ChatListRow(id: .row(1), content: .item(reply(1, "a longer reply")), gap: 18)
        XCTAssertNil(heights.height(of: streamed), "new content is measured again")
        let follower = ChatListRow(id: .row(1), content: .item(reply(1, "a")), gap: 4)
        XCTAssertNil(heights.height(of: follower), "so is a new gap")
        XCTAssertTrue(heights.use(.init(width: 600, options: .init())))
        XCTAssertNil(heights.height(of: row), "another width forgets every height")
        XCTAssertEqual(heights.height(of: ChatListRow(id: .end, content: .end, gap: 22)), 22,
                       "the bottom padding is never measured")
    }

    func testRetainForgetsHeightsOfRowsGoneOnlyPastTheBound() {
        var heights = ChatListHeights()
        heights.use(.init(width: 700, options: .init()))
        for id in 1...10 { heights.record(ChatListRow(id: .row(id), content: .item(reply(id)), gap: 18), height: 40) }
        heights.retain(only: [.row(1)], bound: 20)
        XCTAssertEqual(heights.count, 10, "a page dropped keeps its heights for when it comes back")
        heights.retain(only: [.row(1)], bound: 2)
        XCTAssertEqual(heights.count, 1)
    }

    func testEstimatesGrowWithTheTextAndIncludeTheGap() {
        let short = ChatListRow(id: .row(1), content: .item(reply(1, "hi")), gap: 18)
        let long = ChatListRow(id: .row(1), content: .item(reply(1, String(repeating: "word ", count: 400))), gap: 18)
        XCTAssertGreaterThan(ChatListHeights.estimate(long, width: 700), ChatListHeights.estimate(short, width: 700))
        XCTAssertGreaterThan(ChatListHeights.estimate(short, width: 700), 18)
    }
}
