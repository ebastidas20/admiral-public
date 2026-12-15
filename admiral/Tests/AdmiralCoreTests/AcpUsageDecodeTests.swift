import XCTest
@testable import AdmiralCore

/// `usage_update` as claude-agent-acp 0.100.0 sends it (verbatim, account fields removed).
final class AcpUsageDecodeTests: XCTestCase {
    private func decodeAll(_ update: String) -> [AcpUpdate] {
        let p = try! JSONDecoder().decode(
            JSONValue.self, from: Data(#"{"sessionId":"S","update":\#(update)}"#.utf8))
        return AcpUpdate.decode(p)?.updates ?? []
    }

    func testAUsageUpdateWithCostIsUsageThenQueryFinished() {
        let u = decodeAll("""
        {"sessionUpdate":"usage_update","used":67622,"size":1000000,"cost":{"amount":1.0,"currency":"USD"},
         "_meta":{"_claude/origin":{"kind":"human"},"_claude/model":"claude-opus-5-5"}}
        """)
        XCTAssertEqual(u, [.usage(context: ContextUsage(used: 67_622, size: 1_000_000, model: "claude-opus-5-5"),
                                  weekly: nil),
                           .queryFinished])
    }

    func testAUsageUpdateWithoutCostIsUsageOnly() {
        let u = decodeAll(#"{"sessionUpdate":"usage_update","used":10,"size":200000}"#)
        XCTAssertEqual(u, [.usage(context: ContextUsage(used: 10, size: 200_000, model: nil), weekly: nil)])
    }

    func testARateLimitRidesOnTheUsageUpdate() {
        let u = decodeAll("""
        {"sessionUpdate":"usage_update","used":44124,"size":1000000,
         "_meta":{"_claude/model":"claude-opus-5-5","_claude/rateLimit":{"status":"allowed",
          "resetsAt":1796716800,"rateLimitType":"seven_day","unifiedWindows":{"seven_day":
          {"utilization":0.05,"resetsAt":1796716800,"status":"allowed"}}}}}
        """)
        guard case let .usage(context, weekly)? = u.first else { return XCTFail("\(u)") }
        XCTAssertEqual(context.used, 44_124)
        XCTAssertEqual(weekly?.utilization ?? -1, 5, accuracy: 0.0001)
    }

    func testAnOutOfRangeUsedDecodesWithoutACrashAndWithoutUsage() {
        let u = decodeAll(#"{"sessionUpdate":"usage_update","used":1e30,"size":200000}"#)
        XCTAssertFalse(u.contains { if case .usage = $0 { true } else { false } }, "\(u)")
    }
}
