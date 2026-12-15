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

    /// Hidden only while it runs: a row whose end is never reported (ACP without AIR), or one its
    /// producer says may be (every ACP row: AIR's end rests on the agent's word). A PTY row, whose
    /// end the transcript always reports, cannot be.
    func testWhichRowsCanBeDismissed() {
        let now = Date()
        let unreported = BackgroundItem(id: "a", kind: .command, title: "x", startedAt: now, endReported: false,
                                        background: true)
        XCTAssertTrue(unreported.dismissable)
        XCTAssertTrue(BackgroundWork.canDismiss(unreported))
        let pty = BackgroundItem(id: "b", kind: .subagent, title: "x", startedAt: now, endReported: true,
                                 background: false)
        XCTAssertFalse(BackgroundWork.canDismiss(pty))
        var air = pty
        air.dismissable = true
        XCTAssertTrue(BackgroundWork.canDismiss(air))
        air.endedAt = now
        XCTAssertFalse(BackgroundWork.canDismiss(air), "an ended row goes by itself")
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

    /// A PTY tab's context is its transcript's last request, from the same tick's read, and it
    /// publishes even when no background row changed.
    @MainActor
    func testAPTYTabsContextIsItsTranscriptsLastRequest() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ctx-pty-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let path = dir.appendingPathComponent("s1.jsonl").path
        let line = #"{"type":"assistant","timestamp":"2026-11-05T10:00:00.000Z","message":{"id":"m1","model":"claude-opus-5-5","content":[{"type":"text","text":"hi"}],"usage":{"input_tokens":2,"cache_creation_input_tokens":300,"cache_read_input_tokens":45000,"output_tokens":9}}}"#
        try Data((line + "\n").utf8).write(to: URL(fileURLWithPath: path))
        let manager = SessionManager(
            host: FakeTerminalHost(), claudeHome: dir, executablePath: "/bin/echo", supportDir: dir)
        var tab = AgentSession(callsign: "pty", cwd: dir.path, token: "T")
        tab.transcriptPath = path
        manager.register(tab)
        manager.refreshBackgroundWork(tab.id)
        let deadline = Date().addingTimeInterval(3)
        while manager.sessions.first?.contextUsage == nil, Date() < deadline {
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        let context = manager.sessions.first?.contextUsage
        XCTAssertEqual(context?.used, 45_302)
        XCTAssertEqual(context?.size, 0)
        XCTAssertEqual(context?.model, "claude-opus-5-5")
        XCTAssertEqual(manager.sessions.first?.backgroundWork, [], "no background row for it")
    }

    /// Work that started before this claude was spawned died with the old process; work still open
    /// once claude exited (`.shell`) died with it too. Neither sends a `<task-notification>`.
    @MainActor
    func testPTYWorkThatDiedWithItsClaudeEndsStopped() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("bg-dead-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let path = dir.appendingPathComponent("s1.jsonl").path
        func launch(_ id: String, _ ts: String) -> String {
            #"{"type":"assistant","timestamp":"\#(ts)","message":{"content":[{"type":"tool_use","id":"\#(id)","name":"Bash","input":{"command":"sleep 9","run_in_background":true}}]}}"#
        }
        let lines = [launch("toolu_old", "2026-11-05T10:00:00.000Z"), launch("toolu_new", "2026-11-05T12:00:00.000Z")]
        try Data((lines.joined(separator: "\n") + "\n").utf8).write(to: URL(fileURLWithPath: path))
        let manager = SessionManager(
            host: FakeTerminalHost(), claudeHome: dir, executablePath: "/bin/echo", supportDir: dir)
        var tab = AgentSession(callsign: "pty", cwd: dir.path, token: "T")
        tab.transcriptPath = path
        tab.spawnedAt = ISO8601DateFormatter().date(from: "2026-11-05T11:00:00Z")
        manager.register(tab)
        let now = ISO8601DateFormatter().date(from: "2026-11-05T12:30:00Z") ?? Date()
        func tick() async throws {
            manager.refreshBackgroundWork(tab.id, now: now)
            try await Task.sleep(nanoseconds: 20_000_000)
            while manager.backgroundRefreshingIDs.contains(tab.id) { try await Task.sleep(nanoseconds: 5_000_000) }
        }
        try await tick()
        let rows = manager.sessions.first?.backgroundWork ?? []
        XCTAssertEqual(rows.first { $0.id == "toolu_old" }?.outcome, .stopped, "started before this claude")
        XCTAssertNil(rows.first { $0.id == "toolu_new" }?.outcome, "started under this claude: still running")
        manager.applyStatus(.shell, to: tab.id)
        try await tick()
        XCTAssertEqual(manager.sessions.first?.backgroundWork.first { $0.id == "toolu_new" }?.outcome, .stopped)
    }

    /// claude reports a persistent monitor as `timeoutMs: 0, persistent: true`: it never expires.
    func testAPersistentMonitorNeverExpires() {
        XCTAssertNil(BackgroundWork.monitorExpiry(start: t0, timeoutMs: 0, persistent: true))
        XCTAssertNil(BackgroundWork.monitorExpiry(start: t0, timeoutMs: 60_000, persistent: true))
        XCTAssertNil(BackgroundWork.monitorExpiry(start: t0, timeoutMs: 0, persistent: false))
        XCTAssertEqual(BackgroundWork.monitorExpiry(start: t0, timeoutMs: 60_000, persistent: false),
                       t0.addingTimeInterval(60))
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
