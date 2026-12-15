import XCTest
@testable import AdmiralCore

/// The context chip's text and its hover (also its accessibility label), every variant.
final class ContextHoverTests: XCTestCase {
    private let asOf = Date(timeIntervalSince1970: 1_000_000)
    /// A fixed "13:02"-style clock without a locale: `asOf` is 13:02, each minute after it adds one.
    private func time(_ d: Date) -> String {
        let m = Int(d.timeIntervalSince(Date(timeIntervalSince1970: 1_000_000)) / 60)
        return "13:\(String(format: "%02d", 2 + m))"
    }

    private func known(_ used: Int) -> ContextUsage {
        ContextUsage(used: used, size: 1_000_000, model: "claude-opus-5-5", asOf: asOf)
    }

    func testChipText() {
        XCTAssertEqual(known(230_400).chipText, "230k / 1M")
        XCTAssertEqual(ContextUsage(used: 458_000, size: 0, model: nil).chipText, "458k", "unknown size: no window")
    }

    func testNormal() {
        XCTAssertEqual(known(230_400).hoverText(now: asOf, compactedAt: nil, running: true, warnPercent: 15,
                                                formatTime: time), """
        Context — this conversation
        230k of 1M tokens used (23%)
        ~770k left before auto-compact
        Model: Opus · as of 13:02
        """)
    }

    func testNearCompact() {
        XCTAssertEqual(known(870_000).hoverText(now: asOf, compactedAt: nil, running: true, warnPercent: 15,
                                                formatTime: time), """
        Context — this conversation
        870k of 1M tokens used (87%)
        ~130k left — the agent will compact soon
        Model: Opus · as of 13:02
        """)
        // The warning switched off (nil percent): the plain headroom line.
        XCTAssertTrue(known(870_000).hoverText(now: asOf, compactedAt: nil, running: true, warnPercent: nil,
                                               formatTime: time).contains("~130k left before auto-compact"))
    }

    func testCompactedWithinTenMinutes() {
        let compacted = asOf.addingTimeInterval(3 * 60)
        let text = known(40_000).hoverText(now: asOf.addingTimeInterval(9 * 60), compactedAt: compacted,
                                           running: true, warnPercent: 15, formatTime: time)
        XCTAssertEqual(text, """
        Context — this conversation
        40k of 1M tokens used (4%) — compacted 13:05
        Model: Opus · as of 13:02
        """)
        let later = known(40_000).hoverText(now: compacted.addingTimeInterval(10 * 60 + 1), compactedAt: compacted,
                                            running: true, warnPercent: 15, formatTime: time)
        XCTAssertFalse(later.contains("compacted"), "older than 10 minutes: not mentioned")
        XCTAssertTrue(later.contains("~960k left before auto-compact"))
    }

    func testUnknownSize() {
        let c = ContextUsage(used: 458_000, size: 0, model: "claude-opus-5-5", asOf: asOf)
        XCTAssertEqual(c.hoverText(now: asOf, compactedAt: nil, running: true, warnPercent: 15, formatTime: time), """
        Context — this conversation
        458k tokens in the last request
        Window size unknown, so no compact warning
        Model: Opus · as of 13:02
        """)
    }

    func testAgentNotRunning() {
        let text = known(230_400).hoverText(now: asOf.addingTimeInterval(3600), compactedAt: nil, running: false,
                                            warnPercent: 15, formatTime: time)
        XCTAssertEqual(text.split(separator: "\n").last, "Last reading 13:02 · the agent isn't running")
        XCTAssertFalse(text.contains("Model:"))
    }

    func testNoModel() {
        let c = ContextUsage(used: 5_000, size: 200_000, model: nil, asOf: asOf)
        XCTAssertEqual(c.hoverText(now: asOf, compactedAt: nil, running: true, warnPercent: 15, formatTime: time)
            .split(separator: "\n").last, "As of 13:02")
    }

    func testPercentRoundsAndAnEqualReadingIgnoresItsTime() {
        XCTAssertEqual(known(234_600).percent, 23)
        XCTAssertEqual(known(235_000).percent, 24)
        XCTAssertNil(ContextUsage(used: 1, size: 0, model: nil).percent)
        let a = known(10), b = ContextUsage(used: 10, size: 1_000_000, model: "claude-opus-5-5", asOf: Date())
        XCTAssertTrue(a.sameReading(b))
        XCTAssertFalse(a.sameReading(known(11)))
    }
}
