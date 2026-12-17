import XCTest
@testable import AdmiralCore

/// The process-tree walk and the transcript lookup run only for a tab with a claude to find: one walk
/// in flight, a miss backed off.
extension SessionManagerIdleTests {
    private var bash: AgentType {
        AgentType(id: "bash", displayName: "Bash", executableName: "zsh",
                  defaultArgs: ["-il"], symbolName: "terminal")
    }

    func testABashTabNeverWalksTheProcessTree() async throws {
        let manager = manager()
        let lookups = Tally()
        manager.claudePidLookup = { _ in lookups.bump(); return nil }
        let shell = manager.commission(callsign: "shell", cwd: support.path, agentType: bash)
        manager.resolveClaudePID(for: shell.id)
        try await drain()
        XCTAssertEqual(lookups.value, 0, "a bash tab has no claude to find")
    }

    func testAMissIsNotRetriedForThirtySecondsUnlessThePidChanges() async throws {
        let host = FakeTerminalHost()
        let manager = manager(host)
        var now = Date(timeIntervalSince1970: 1_000_000)
        manager.now = { now }
        let lookups = Tally()
        manager.claudePidLookup = { _ in lookups.bump(); return nil }
        let s = manager.commission(callsign: "a", cwd: support.path)

        manager.resolveClaudePID(for: s.id)
        try await waitUntil("first lookup") { lookups.value == 1 }
        try await drain()
        manager.resolveClaudePID(for: s.id)
        now += 29
        manager.resolveClaudePID(for: s.id)
        try await drain()
        XCTAssertEqual(lookups.value, 1, "a miss backs off")

        now += 2
        manager.resolveClaudePID(for: s.id)
        try await waitUntil("retry after the back-off") { lookups.value == 2 }

        // A new driver pid (the tab relaunched its process) is asked about at once.
        try await drain()
        manager.resolveClaudePID(for: s.id)
        try await drain()
        XCTAssertEqual(lookups.value, 2, "the second miss backs off too")
        manager.drivers[s.id] = PTYSessionDriver(
            host: host, handle: FakeTerminalHost.Handle(pid: 9999), claudeHome: support,
            session: { nil }, sendPeerMessage: { _, _, _ in })
        manager.resolveClaudePID(for: s.id)
        try await waitUntil("a new pid is asked about") { lookups.value == 3 }
    }

    func testASlowLookupNeverOverlapsTheNextTick() async throws {
        let manager = manager()
        let gate = DispatchSemaphore(value: 0)
        let lookups = Tally()
        manager.claudePidLookup = { _ in lookups.bump(); gate.wait(); return 777 }
        let s = manager.commission(callsign: "a", cwd: support.path)

        manager.resolveClaudePID(for: s.id)
        try await waitUntil("lookup started") { lookups.value == 1 }
        manager.resolveClaudePID(for: s.id)
        manager.resolveClaudePID(for: s.id)
        try await drain()
        XCTAssertEqual(lookups.value, 1, "one lookup in flight at a time")
        gate.signal()
        try await waitUntil("pid adopted") { manager.sessions.first?.claudePID == 777 }
        manager.resolveClaudePID(for: s.id)
        try await drain()
        XCTAssertEqual(lookups.value, 1, "a found pid stays cached")
    }

    /// A bash tab's folder can hold another tab's fresh transcript: it must never be adopted.
    func testABashTabNeverAdoptsATranscript() async throws {
        let manager = manager()
        let cwd = support.appendingPathComponent("work").path
        let shell = manager.commission(callsign: "shell", cwd: cwd, agentType: bash)
        let projectDir = support.appendingPathComponent("projects/\(TranscriptLocator.encodeProjectDir(cwd))")
        try FileManager.default.createDirectory(at: projectDir, withIntermediateDirectories: true)
        let other = projectDir.appendingPathComponent("\(UUID().uuidString).jsonl")
        try (#"{"type":"user","message":{"role":"user","content":"not yours"}}"# + "\n")
            .write(to: other, atomically: true, encoding: .utf8)

        for _ in 0..<5 {
            manager.resolveTranscript(for: shell.id)
            try await drain()
        }
        XCTAssertNil(manager.sessions.first { $0.id == shell.id }?.transcriptPath)
    }
}
