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

    private func known(_ used: Int, at: Date? = nil) -> ContextUsage {
        ContextUsage(used: used, size: 1_000_000, model: "claude-opus-5-5", asOf: at ?? asOf)
    }

    private func hover(_ c: ContextUsage, now: Date? = nil, compactedAt: Date? = nil, running: Bool = true,
                       runner: ContextUsage.Runner = .agent, warnPercent: Int? = 15) -> String {
        c.hoverText(now: now ?? asOf, compactedAt: compactedAt, running: running, runner: runner,
                    warnPercent: warnPercent, formatTime: time)
    }

    func testChipText() {
        XCTAssertEqual(known(230_400).chipText, "230k / 1M")
        XCTAssertEqual(ContextUsage(used: 458_000, size: 0, model: nil).chipText, "458k", "unknown size: no window")
    }

    func testNormal() {
        XCTAssertEqual(hover(known(230_400)), """
        Context — this conversation
        230k of 1M tokens used (23%)
        ~770k left before auto-compact
        Model: Opus · as of 13:02
        """)
    }

    func testNearCompact() {
        XCTAssertEqual(hover(known(870_000)), """
        Context — this conversation
        870k of 1M tokens used (87%)
        ~130k left — the agent will compact soon
        Model: Opus · as of 13:02
        """)
        // The warning switched off (nil percent): the plain headroom line.
        XCTAssertTrue(hover(known(870_000), warnPercent: nil).contains("~130k left before auto-compact"))
    }

    func testCompactedWithinTenMinutes() {
        let compacted = asOf.addingTimeInterval(3 * 60)
        // The first reading after the compaction.
        let after = known(40_000, at: compacted.addingTimeInterval(60))
        XCTAssertEqual(hover(after, now: asOf.addingTimeInterval(9 * 60), compactedAt: compacted), """
        Context — this conversation
        40k of 1M tokens used (4%) — compacted 13:05
        Model: Opus · as of 13:06
        """)
        let later = hover(after, now: compacted.addingTimeInterval(10 * 60 + 1), compactedAt: compacted)
        XCTAssertFalse(later.contains("compacted"), "older than 10 minutes: not mentioned")
        XCTAssertTrue(later.contains("~960k left before auto-compact"))
    }

    /// A reading from before the last compaction no longer describes the window: no headroom line,
    /// and no warning however full it was.
    func testAReadingThatPredatesTheCompactionDropsItsHeadroomAndWarning() {
        let compacted = asOf.addingTimeInterval(60)
        let stale = known(870_000)
        XCTAssertTrue(stale.predates(compactedAt: compacted))
        XCTAssertFalse(stale.warns(warnPercent: 15, compactedAt: compacted, running: true),
                       "no amber after the compaction")
        XCTAssertTrue(stale.warns(warnPercent: 15, compactedAt: asOf.addingTimeInterval(-60), running: true),
                      "an older one counts")
        XCTAssertTrue(stale.warns(warnPercent: 15, compactedAt: nil, running: true))
        XCTAssertFalse(stale.warns(warnPercent: nil, compactedAt: nil, running: true), "the warning switched off")
        // Past the 10 minutes the compaction is not mentioned, and still no line 3.
        let text = hover(stale, now: compacted.addingTimeInterval(20 * 60), compactedAt: compacted)
        XCTAssertEqual(text, """
        Context — this conversation
        870k of 1M tokens used (87%)
        Model: Opus · as of 13:02
        """)
    }

    /// A stopped tab is never amber anywhere: the chip and the sidebar mark read `Display.warns`, and
    /// the hover never says it will compact soon. One decision of "running" feeds all three.
    func testAStoppedTabNeverWarnsOnTheChipTheSidebarOrTheHover() {
        let near = known(870_000)
        func display(running: Bool) -> ContextUsage.Display {
            near.display(now: asOf, compactedAt: nil, running: running, runner: .agent, warnPercent: 15,
                         formatTime: time)
        }
        let live = display(running: true), stopped = display(running: false)
        XCTAssertTrue(live.warns, "running: the chip is amber and the sidebar mark shows")
        XCTAssertFalse(live.stale)
        XCTAssertTrue(live.hover.contains("the agent will compact soon"))
        XCTAssertFalse(stopped.warns, "stopped: no amber chip, no sidebar mark")
        XCTAssertTrue(stopped.stale, "stopped: the chip is dimmed")
        XCTAssertEqual(stopped.hover, """
        Context — this conversation
        870k of 1M tokens used (87%)
        ~130k left before auto-compact
        Last reading 13:02 · the agent isn't running
        """)
        XCTAssertFalse(near.warns(warnPercent: 15, compactedAt: nil, running: false))
    }

    func testTimeLabelReusesItsFormatter() {
        let a = ContextUsage.formatter("jmm", calendar: .current, locale: .current)
        XCTAssertTrue(a === ContextUsage.formatter("jmm", calendar: .current, locale: .current))
        XCTAssertFalse(a === ContextUsage.formatter("jmm", calendar: .current, locale: Locale(identifier: "en_GB")))
    }

    func testUnknownSize() {
        let c = ContextUsage(used: 458_000, size: 0, model: "claude-opus-5-5", asOf: asOf)
        XCTAssertEqual(hover(c, runner: .claude), """
        Context — this conversation
        458k tokens in the last request
        Window size unknown, so no compact warning
        Model: Opus · as of 13:02
        """)
    }

    func testNotRunningSaysWhichRunner() {
        let agent = hover(known(230_400), now: asOf.addingTimeInterval(3600), running: false, runner: .agent)
        XCTAssertEqual(agent.split(separator: "\n").last, "Last reading 13:02 · the agent isn't running")
        XCTAssertFalse(agent.contains("Model:"))
        let claude = hover(ContextUsage(used: 458_000, size: 0, model: "claude-opus-5-5", asOf: asOf),
                           running: false, runner: .claude)
        XCTAssertEqual(claude.split(separator: "\n").last, "Last reading 13:02 · claude isn't running")
    }

    /// A replayed reading (`session/load`) has no time of its own: no "as of", ever.
    func testAReadingWithNoTimeSaysNoTime() {
        let replayed = ContextUsage(used: 230_400, size: 1_000_000, model: "claude-opus-5-5")
        XCTAssertFalse(replayed.hasTime)
        XCTAssertEqual(hover(replayed).split(separator: "\n").last, "Model: Opus")
        XCTAssertEqual(hover(replayed, running: false).split(separator: "\n").last,
                       "Last reading from an earlier session · the agent isn't running")
        let noModel = ContextUsage(used: 5_000, size: 200_000, model: nil)
        XCTAssertEqual(hover(noModel).split(separator: "\n").count, 3, "no time and no model: no last line")
    }

    func testNoModel() {
        let c = ContextUsage(used: 5_000, size: 200_000, model: nil, asOf: asOf)
        XCTAssertEqual(hover(c).split(separator: "\n").last, "As of 13:02")
    }

    func testPercentRoundsAndAnEqualReadingIgnoresItsTime() {
        XCTAssertEqual(known(234_600).percent, 23)
        XCTAssertEqual(known(235_000).percent, 24)
        XCTAssertNil(ContextUsage(used: 1, size: 0, model: nil).percent)
        let a = known(10), b = ContextUsage(used: 10, size: 1_000_000, model: "claude-opus-5-5", asOf: Date())
        XCTAssertTrue(a.sameReading(b))
        XCTAssertFalse(a.sameReading(known(11)))
    }

    // MARK: - Time labels

    func testTimeLabelSaysTheDayWhenNotToday() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "UTC"))
        let locale = Locale(identifier: "en_GB")
        let now = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-12-15T18:00:00Z"))
        func label(_ iso: String) throws -> String {
            ContextUsage.timeLabel(try XCTUnwrap(ISO8601DateFormatter().date(from: iso)), now: now,
                                   calendar: calendar, locale: locale)
        }
        XCTAssertEqual(try label("2026-12-15T13:02:00Z"), "13:02")
        XCTAssertEqual(try label("2026-12-14T13:02:00Z"), "yesterday 13:02")
        XCTAssertEqual(try label("2026-12-12T13:02:00Z"), "12 Dec, 13:02")
        XCTAssertEqual(try label("2025-12-12T13:02:00Z"), "12 Dec 2025, 13:02")
    }
}
