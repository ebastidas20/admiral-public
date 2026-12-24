import XCTest
@testable import AdmiralCore

/// `PublishThrottle`: at most one change passed on per interval, the first at once, the rest folded
/// into one at the interval's end; an immediate change always at once.
final class PublishThrottleTests: XCTestCase {
    private var clock = 0.0
    private var scheduled: [(at: Double, run: () -> Void)] = []
    private var sends: [Double] = []

    private func throttle() -> PublishThrottle {
        PublishThrottle(interval: 0.1, now: { [unowned self] in clock },
                        schedule: { [unowned self] delay, run in scheduled.append((clock + delay, run)) },
                        send: { [unowned self] in sends.append(clock) })
    }

    private func advance(to t: Double) {
        clock = t
        let due = scheduled.filter { $0.at <= t }
        scheduled.removeAll { $0.at <= t }
        due.forEach { $0.run() }
    }

    func testTheFirstChangeGoesAtOnceAndABurstGoesAsOneAtTheIntervalsEnd() {
        let t = throttle()
        t.changed()
        XCTAssertEqual(sends, [0])
        for step in 1...9 {
            advance(to: Double(step) * 0.01)
            t.changed()
        }
        XCTAssertEqual(sends, [0], "the burst waits")
        XCTAssertEqual(scheduled.count, 1, "one send scheduled for the whole burst")
        advance(to: 0.1)
        XCTAssertEqual(sends, [0, 0.1])
        XCTAssertEqual(t.sent, 2)
        XCTAssertEqual(t.folded, 9)
    }

    func testAfterAQuietSpellTheNextChangeGoesAtOnce() {
        let t = throttle()
        t.changed()
        advance(to: 0.5)
        t.changed()
        XCTAssertEqual(sends, [0, 0.5])
        XCTAssertTrue(scheduled.isEmpty)
    }

    func testAnImmediateChangeGoesAtOnceAndCoversWhatWasWaiting() {
        let t = throttle()
        t.changed()
        advance(to: 0.02)
        t.changed()                    // waits for 0.1
        advance(to: 0.03)
        t.changed(immediate: true)     // the reader acted
        XCTAssertEqual(sends, [0, 0.03])
        advance(to: 0.1)
        XCTAssertEqual(sends, [0, 0.03], "what waited went with the immediate change")
        advance(to: 0.12)
        t.changed()
        XCTAssertEqual(sends, [0, 0.03], "an interval after the immediate one has not passed")
        advance(to: 0.13)
        XCTAssertEqual(sends, [0, 0.03, 0.13])
    }
}
