import XCTest
@testable import AdmiralCore

/// What a background row is and says: only what its source reported.
final class BackgroundWorkTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_800_000_000)

    private func item(_ id: String, endReported: Bool = true) -> BackgroundItem {
        BackgroundItem(id: id, kind: .subagent, title: id, startedAt: t0, endReported: endReported, background: false)
    }

    func testRunningRowsShowAndEndedOnesLingerThenGo() {
        var ended = item("ended")
        ended.endedAt = t0.addingTimeInterval(10)
        ended.outcome = .done
        let rows = [item("running"), ended]
        XCTAssertEqual(BackgroundWork.visible(rows, dismissed: [], now: t0.addingTimeInterval(15)).map(\.id),
                       ["running", "ended"])
        let gone = t0.addingTimeInterval(10 + BackgroundWork.linger)
        XCTAssertEqual(BackgroundWork.visible(rows, dismissed: [], now: gone).map(\.id),
                       ["running"])
    }

    func testAnExpiredMonitorAndADismissedRowAreGone() {
        var monitor = BackgroundItem(id: "m", kind: .monitor, title: "watch", startedAt: t0, endReported: false,
                                     background: true)
        monitor.expiresAt = t0.addingTimeInterval(60)
        let rows = [monitor, item("x", endReported: false)]
        XCTAssertEqual(BackgroundWork.visible(rows, dismissed: ["x"], now: t0.addingTimeInterval(30)).map(\.id), ["m"])
        XCTAssertEqual(BackgroundWork.visible(rows, dismissed: [], now: t0.addingTimeInterval(61)).map(\.id), ["x"])
    }

    func testElapsedAndTokenLabels() {
        XCTAssertEqual(BackgroundWork.elapsed(45.9), "45s")
        XCTAssertEqual(BackgroundWork.elapsed(72), "1m 12s")
        XCTAssertEqual(BackgroundWork.elapsed(3 * 3600 + 180), "3h 03m")
        XCTAssertEqual(BackgroundWork.tokenLabel(840), "840 tokens")
        XCTAssertEqual(BackgroundWork.tokenLabel(72_306), "72.3k tokens")
        XCTAssertEqual(BackgroundWork.tokenLabel(1_250_000), "1.2M tokens")
    }

    /// Running: time and calls. Never-reported end: "started … ago". Ended: outcome, tokens, time.
    func testTheStatusSaysOnlyWhatWasReported() {
        var running = item("r")
        running.toolUses = 8
        XCTAssertEqual(BackgroundWork.status(running, now: t0.addingTimeInterval(72)), "1m 12s · 8 tool uses")
        var launched = item("l", endReported: false)
        launched.lastActivityAt = t0.addingTimeInterval(700)
        XCTAssertEqual(BackgroundWork.status(launched, now: t0.addingTimeInterval(720)),
                       "started 12m 00s ago · last call 20s ago")
        var done = item("d")
        done.endedAt = t0.addingTimeInterval(76)
        done.outcome = .done
        done.tokens = 72_306
        done.toolUses = 7
        XCTAssertEqual(BackgroundWork.status(done, now: t0.addingTimeInterval(80)),
                       "done · 72.3k tokens · 7 tool uses · 1m 16s")
        var stopped = item("s", endReported: false)
        stopped.endedAt = t0.addingTimeInterval(5)
        stopped.outcome = .stopped
        XCTAssertEqual(BackgroundWork.status(stopped, now: t0.addingTimeInterval(6)), "stopped · 5s")
    }
}
