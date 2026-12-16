import XCTest
@testable import AdmiralCore

/// Goals off: Admiral never asks for goals (no prompt reminder, visible or not) and never
/// reviews them at Stop. Another feature's prompt context still goes out.
final class GoalsSwitchTests: XCTestCase {
    private var base: URL!
    private let sid = "sid-switch"
    private let token = "tok-switch"

    override func setUp() {
        base = FileManager.default.temporaryDirectory.appendingPathComponent("goals-switch-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
    }
    override func tearDown() { try? FileManager.default.removeItem(at: base) }

    private func prompt() async -> String? {
        await HookDispatcher.handle(
            cliType: "claude", event: "UserPromptSubmit",
            payload: Data(#"{"hook_event_name":"UserPromptSubmit","session_id":"\#(sid)","prompt":"go"}"#.utf8),
            base: base, token: token)
    }

    private func stop() async -> String? {
        await HookDispatcher.handle(
            cliType: "claude", event: "Stop",
            payload: Data(#"{"hook_event_name":"Stop","session_id":"\#(sid)"}"#.utf8),
            base: base, token: token)
    }

    func testOnByDefault() {
        XCTAssertTrue(GoalsSwitch.isOn(base: base))
        GoalsSwitch.set(false, base: base)
        XCTAssertFalse(GoalsSwitch.isOn(base: base))
        GoalsSwitch.set(true, base: base)
        XCTAssertTrue(GoalsSwitch.isOn(base: base))
    }

    func testOnThePromptCarriesTheReminder() async throws {
        let reply = await prompt()
        let out = try XCTUnwrap(reply)
        XCTAssertTrue(out.contains("ADMIRAL GOALS"), out)
    }

    func testOffThePromptSaysNothingAboutGoals() async {
        GoalsSwitch.set(false, base: base)
        let out = await prompt()
        XCTAssertNil(out, out ?? "")
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: AdmiralPaths.goalsRemindedFile(base: base, session: sid).path))
    }

    func testOffThereIsNoGoalReviewAtStop() async throws {
        guard case let .success(goals) = SessionGoals.make(from: ["ship it"]) else { return XCTFail("fixture") }
        GoalsStore(base: base).set(goals, forSession: sid)
        _ = await prompt()                       // arms this prompt's review budget
        let reply = await stop()
        let on = try XCTUnwrap(reply)
        XCTAssertTrue(on.contains("goal review"), on)   // proves the fixture would block

        _ = await prompt()
        GoalsSwitch.set(false, base: base)
        let off = await stop()
        XCTAssertNil(off, off ?? "")
    }

    func testOffAnotherFeaturesPromptContextStillGoesOut() throws {
        GoalsSwitch.set(false, base: base)
        let payload = Data(#"{"hook_event_name":"UserPromptSubmit","session_id":"\#(sid)","prompt":"go"}"#.utf8)
        let out = try XCTUnwrap(GoalsReminder.promptJSON(payload: payload, base: base, prepending: "GROUP CONTEXT"))
        XCTAssertTrue(out.contains("GROUP CONTEXT"), out)
        XCTAssertFalse(out.contains("ADMIRAL GOALS"), out)
        XCTAssertFalse(out.contains("systemMessage"), out)
    }
}
