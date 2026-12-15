import XCTest
@testable import AdmiralCore

final class AcpUsageTests: XCTestCase {
    private func json(_ s: String) -> JSONValue { try! JSONDecoder().decode(JSONValue.self, from: Data(s.utf8)) }

    func testTokenLabels() {
        XCTAssertEqual(ContextUsage.tokens(999), "999")
        XCTAssertEqual(ContextUsage.tokens(1_234), "1.2k")
        XCTAssertEqual(ContextUsage.tokens(1_000), "1k")
        XCTAssertEqual(ContextUsage.tokens(230_400), "230k")
        XCTAssertEqual(ContextUsage.tokens(1_000_000), "1M")
        XCTAssertEqual(ContextUsage.tokens(1_500_000), "1.5M")
    }

    func testModelLabel() {
        XCTAssertEqual(ContextUsage.modelLabel("claude-opus-5-5"), "Opus")
        XCTAssertEqual(ContextUsage.modelLabel("claude-haiku-5-5"), "Haiku")
        XCTAssertEqual(ContextUsage.modelLabel("some-gateway-model"), "some-gateway-model")
        XCTAssertNil(ContextUsage.modelLabel(nil))
    }

    func testReadoutAndDetail() {
        let c = ContextUsage(used: 870_000, size: 1_000_000, model: "claude-opus-5-5")
        XCTAssertEqual(c.readout, "ctx 870k/1M · Opus")
        XCTAssertEqual(c.detail, "ctx 870k / 1M · Opus — ~130k left before auto-compact")
        XCTAssertEqual(c.accessibilityValue, "Context 87 percent, Opus")
        XCTAssertEqual(ContextUsage(used: 5, size: 10, model: nil).readout, "ctx 5/10")
    }

    func testNearCompactIsHeadroomNotFill() {
        let c = ContextUsage(used: 850_000, size: 1_000_000, model: nil)
        XCTAssertTrue(c.nearCompact(warnPercent: 15))     // 150k left = 15%
        XCTAssertFalse(c.nearCompact(warnPercent: 10))
        XCTAssertFalse(ContextUsage(used: 0, size: 0, model: nil).nearCompact(warnPercent: 15), "unknown size never warns")
        // A switch to a smaller window re-evaluates: the same `used` is now past the line.
        XCTAssertTrue(ContextUsage(used: 190_000, size: 200_000, model: nil).nearCompact(warnPercent: 15))
    }

    /// Verbatim shape of a 0.100.0 `session/prompt` result (`_meta.quota`).
    func testTurnTokensFromPromptResult() {
        let r = json("""
        {"stopReason":"end_turn","usage":{"inputTokens":4,"outputTokens":535,"cachedReadTokens":60079,
         "cachedWriteTokens":54614,"totalTokens":115232},
         "_meta":{"quota":{"token_count":{"totalTokens":115232,"inputTokens":4,"cachedInputTokens":60079,
          "cachedWriteTokens":54614,"outputTokens":535,"reasoningOutputTokens":0},
          "model_usage":[{"model":"claude-haiku-5-5","token_count":{"totalTokens":1405,"inputTokens":1389,
           "cachedInputTokens":0,"cachedWriteTokens":0,"outputTokens":16,"reasoningOutputTokens":0}},
          {"model":"claude-opus-5-5","token_count":{"totalTokens":211558,"inputTokens":8,
           "cachedInputTokens":60079,"cachedWriteTokens":150852,"outputTokens":619,"reasoningOutputTokens":0}}]}}}
        """)
        let t = TurnTokens.parse(promptResult: r)
        XCTAssertEqual(t?.total, 212_963, "the sum of the per-model rows")
        XCTAssertEqual(t?.output, 635)
        XCTAssertEqual(t?.cacheRead, 60_079)
        XCTAssertEqual(t?.byModel.map(\.model), ["claude-opus-5-5", "claude-haiku-5-5"], "largest first")
        XCTAssertEqual(t?.summary, "635 out · 60k cached · 213k total")
        XCTAssertEqual(t?.byModel.first?.summary, "619 out · 60k cached · 212k total")
    }

    /// Verbatim turn 1 from 0.100.0: `token_count` is the last query's context, the rows are the spend.
    func testTurnTokensSumTheModelRowsNotTheLastQuery() {
        let r = json("""
        {"stopReason":"end_turn","usage":{"inputTokens":2,"outputTokens":5,"cachedReadTokens":11387,
         "cachedWriteTokens":32152,"totalTokens":43546},"_meta":{"quota":{"token_count":{"totalTokens":43546,
         "inputTokens":2,"cachedInputTokens":11387,"cachedWriteTokens":32152,"outputTokens":5,
         "reasoningOutputTokens":0},"model_usage":[{"model":"claude-haiku-5-5","token_count":{"totalTokens":1196,
         "inputTokens":1181,"cachedInputTokens":0,"cachedWriteTokens":0,"outputTokens":15,
         "reasoningOutputTokens":0}},{"model":"claude-opus-5-5","token_count":{"totalTokens":43546,
         "inputTokens":2,"cachedInputTokens":11387,"cachedWriteTokens":32152,"outputTokens":5,
         "reasoningOutputTokens":0}}]}}}
        """)
        let t = TurnTokens.parse(promptResult: r)
        XCTAssertEqual(t?.total, 44_742)
        XCTAssertEqual(t?.output, 20)
        XCTAssertEqual(t?.cacheRead, 11_387)
        XCTAssertEqual(t?.summary, "20 out · 11k cached · 45k total")
    }

    func testAnOutOfRangeQuotaNumberParsesToZeroNotACrash() {
        let r = json(#"{"usage":{"totalTokens":1e30,"outputTokens":7}}"#)
        let t = TurnTokens.parse(promptResult: r)
        XCTAssertEqual(t?.total, 0)
        XCTAssertEqual(t?.output, 7)
    }

    func testTurnTokensFallsBackToUsageAndIsNilWithoutEither() {
        let r = json(#"{"stopReason":"end_turn","usage":{"inputTokens":1,"outputTokens":2,"totalTokens":3}}"#)
        XCTAssertEqual(TurnTokens.parse(promptResult: r)?.total, 3)
        XCTAssertEqual(TurnTokens.parse(promptResult: r)?.byModel, [])
        XCTAssertNil(TurnTokens.parse(promptResult: json(#"{"stopReason":"end_turn"}"#)))
    }

    /// Verbatim `_claude/rateLimit` from 0.100.0 (account fields removed).
    func testWeeklyFromRateLimitIsPercentNotFraction() {
        let rl = json("""
        {"status":"allowed","resetsAt":1796716800,"rateLimitType":"seven_day","overageStatus":"rejected",
         "isUsingOverage":false,"unifiedWindows":{"seven_day":{"utilization":0.05,"resetsAt":1796716800,
         "status":"allowed"}}}
        """)
        let w = AcpRateLimit.weekly(rl)
        XCTAssertEqual(w?.utilization ?? -1, 5, accuracy: 0.0001)
        XCTAssertEqual(w?.resetsAt, Date(timeIntervalSince1970: 1_796_716_800))
    }

    func testWeeklyIsNilWithoutASevenDayWindow() {
        XCTAssertNil(AcpRateLimit.weekly(nil))
        XCTAssertNil(AcpRateLimit.weekly(json(#"{"status":"allowed","unifiedWindows":{"five_hour":{"utilization":0.2,"resetsAt":1}}}"#)))
        XCTAssertNil(AcpRateLimit.weekly(json(#"{"unifiedWindows":{"seven_day":{"resetsAt":1}}}"#)))
    }

    func testSettingsDefaultsAndClamp() {
        let suite = "usage-\(UUID())", d = UserDefaults(suiteName: suite)!
        defer { d.removePersistentDomain(forName: suite) }
        XCTAssertTrue(ChatUsageSettings.contextReadout(in: d))
        XCTAssertTrue(ChatUsageSettings.compactWarning(in: d))
        XCTAssertEqual(ChatUsageSettings.compactWarnPercent(in: d), 15)
        XCTAssertEqual(ChatUsageSettings.turnTokens(in: d), .collapsed)
        d.set(90, forKey: ChatUsageSettings.compactWarnPercentKey)
        XCTAssertEqual(ChatUsageSettings.compactWarnPercent(in: d), 50)
        d.set("nonsense", forKey: ChatUsageSettings.turnTokensKey)
        XCTAssertEqual(ChatUsageSettings.turnTokens(in: d), .collapsed)
    }
}
