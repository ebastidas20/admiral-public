import XCTest
@testable import AdmiralCore

/// `ChatWindow`: which chat rows are drawn and which stand in as spacers of their measured height.
final class ChatWindowTests: XCTestCase {
    private let key = ChatWindow.Key(width: 800, options: .init())

    /// Ten rows of 100 pt with 18 pt between them, from y = 22.
    private func measured() -> ChatWindow {
        var window = ChatWindow()
        window.reset(for: key)
        for id in 1...10 { window.record(id, height: 100) }
        return window
    }

    func testRowsNearTheVisibleRangeAreDrawnAndTheRestAreNot() {
        let window = measured()
        // Visible 500 ..< 700, margin 100 → 400 ..< 800. Row n spans 22 + (n-1)·118 ..< +100.
        let drawn = window.drawn(ids: Array(1...10), keep: [], spacing: 18, leading: 22,
                                 top: 500, height: 200, margin: 100)
        XCTAssertEqual(drawn, [4, 5, 6, 7])
    }

    func testAnUnmeasuredRowIsDrawnAndNothingDrawnIsLetGoMeanwhile() {
        var window = measured()
        window.record(11, height: 100)
        let ids = [0] + Array(1...11)   // row 0 just paged in, not measured yet
        let drawn = window.drawn(ids: ids, keep: [9, 10, 11], spacing: 18, leading: 22,
                                 top: 0, height: 200, margin: 100)
        XCTAssertEqual(drawn, [0, 9, 10, 11], "the new row is drawn, and the drawn rows are kept")
    }

    /// The first key is only noted; a change of width or choices says so, and keeps the heights
    /// (every row is drawn again, and the ones that changed report it).
    func testANewWidthOrChoiceIsAChangeButKeepsTheHeights() {
        var window = ChatWindow()
        XCTAssertFalse(window.reset(for: key), "the first key is not a change")
        for id in 1...3 { window.record(id, height: 100) }
        XCTAssertFalse(window.reset(for: key), "the same key")
        XCTAssertTrue(window.reset(for: ChatWindow.Key(width: 900, options: .init())))
        XCTAssertTrue(window.reset(for: ChatWindow.Key(width: 900, options: .init(showActivity: false))))
        XCTAssertEqual(window.heights.count, 3)
    }

    func testRecordReturnsTheHeightItReplaces() {
        var window = measured()
        XCTAssertNil(window.record(3, height: 100), "the same height")
        XCTAssertEqual(window.record(3, height: 140), 100)
        XCTAssertNil(window.record(42, height: 10), "a first measurement")
    }

    func testTopOfARowSumsTheRowsAboveIt() {
        let window = measured()
        XCTAssertEqual(window.top(of: 1, in: Array(1...10), spacing: 18, leading: 22), 22)
        XCTAssertEqual(window.top(of: 4, in: Array(1...10), spacing: 18, leading: 22), 22 + 3 * 118)
        XCTAssertNil(window.top(of: 2, in: [99, 1, 2], spacing: 18, leading: 22), "a row above is unmeasured")
    }

    /// Heights of rows gone from the chat are kept up to a bound (a dropped page coming back needs
    /// no re-measure), and dropped past it.
    func testRetainKeepsGoneRowsUpToABound() {
        var window = measured()
        window.retain(only: [1, 2])
        XCTAssertEqual(window.heights.count, 10, "under the bound: kept")
        window.retain(only: [1, 2], bound: 5)
        XCTAssertEqual(Set(window.heights.keys), [1, 2], "past it: only the rows shown")
    }

    /// Rows the timeline marks always-drawn are drawn far from the reader too.
    func testAlwaysDrawnRowsAreDrawnWherever() {
        let window = measured()
        let drawn = window.drawn(ids: Array(1...10), keep: [], always: [1, 10, 99], spacing: 18, leading: 22,
                                 top: 500, height: 200, margin: 100)
        XCTAssertEqual(drawn, [1, 4, 5, 6, 7, 10], "1 and 10 always; 99 is not in the chat")
    }

    func testForgetAll() {
        var window = measured()
        window.forgetAll()
        XCTAssertTrue(window.heights.isEmpty)
    }
}
