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

    /// A PTY tab's background work is read from what claude appended to its transcript.
    @MainActor
    func testAPTYTabsBackgroundWorkIsReadFromItsTranscript() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("bg-pty-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let path = dir.appendingPathComponent("s1.jsonl").path
        let line = #"{"type":"assistant","timestamp":"2026-11-05T10:00:00.000Z","message":{"content":[{"type":"tool_use","id":"toolu_A","name":"Agent","input":{"description":"Map the API"}}]}}"#
        try Data((line + "\n").utf8).write(to: URL(fileURLWithPath: path))
        let manager = SessionManager(
            host: FakeTerminalHost(), claudeHome: dir, executablePath: "/bin/echo", supportDir: dir)
        var tab = AgentSession(callsign: "pty", cwd: dir.path, token: "T")
        tab.transcriptPath = path
        manager.register(tab)
        manager.refreshBackgroundWork(tab.id)
        let deadline = Date().addingTimeInterval(3)
        while manager.sessions.first?.backgroundWork.isEmpty != false, Date() < deadline {
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTAssertEqual(manager.sessions.first?.backgroundWork.map(\.title), ["Map the API"])
        manager.dismissBackgroundItem(tab.id, id: "toolu_A")
        XCTAssertEqual(manager.sessions.first?.backgroundDismissed, ["toolu_A"])
        // The subagent returns; the tick shows it ended, then lets it go once it has lingered.
        let end = #"{"type":"user","timestamp":"2026-11-05T10:00:05.000Z","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"toolu_A","content":"ok","is_error":false}]},"toolUseResult":{"status":"completed","agentId":"a1","totalTokens":10,"totalToolUseCount":1,"totalDurationMs":5000}}"#
        let handle = try FileHandle(forWritingTo: URL(fileURLWithPath: path))
        try handle.seekToEnd()
        try handle.write(contentsOf: Data((end + "\n").utf8))
        try handle.close()
        let ended = ISO8601DateFormatter().date(from: "2026-11-05T10:00:06Z") ?? Date()
        manager.refreshBackgroundWork(tab.id, now: ended)
        while manager.sessions.first?.backgroundWork.first?.outcome == nil, Date() < deadline + 3 {
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTAssertEqual(manager.sessions.first?.backgroundWork.first?.outcome, .done)
        while manager.backgroundRefreshingIDs.contains(tab.id) { try await Task.sleep(nanoseconds: 5_000_000) }
        manager.refreshBackgroundWork(tab.id, now: ended.addingTimeInterval(BackgroundWork.linger + 1))
        while manager.sessions.first?.backgroundWork.isEmpty == false, Date() < deadline + 6 {
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTAssertEqual(manager.sessions.first?.backgroundWork, [])
        manager.delete(tab.id)
        XCTAssertNil(manager.transcriptBackground[tab.id])
    }

    func testTheClockRunsOnlyWhileARowRunsOrLingers() {
        var ended = item("ended")
        ended.endedAt = t0
        let now = t0.addingTimeInterval(3)
        XCTAssertFalse(BackgroundWork.needsClock([], dismissed: [], now: now))
        XCTAssertTrue(BackgroundWork.needsClock([item("r")], dismissed: [], now: now))
        XCTAssertFalse(BackgroundWork.needsClock([item("r")], dismissed: ["r"], now: now))
        XCTAssertTrue(BackgroundWork.needsClock([ended], dismissed: [], now: now), "lingering must still tick")
        let later = t0.addingTimeInterval(BackgroundWork.linger)
        XCTAssertFalse(BackgroundWork.needsClock([ended], dismissed: [], now: later))
        var monitor = BackgroundItem(id: "m", kind: .monitor, title: "w", startedAt: t0, endReported: false,
                                     background: true)
        monitor.expiresAt = t0.addingTimeInterval(60)
        XCTAssertTrue(BackgroundWork.needsClock([monitor], dismissed: [], now: now))
        XCTAssertFalse(BackgroundWork.needsClock([monitor], dismissed: [], now: t0.addingTimeInterval(61)))
    }
}
