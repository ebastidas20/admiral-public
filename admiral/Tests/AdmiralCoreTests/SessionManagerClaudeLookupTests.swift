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

    /// Asks for the tab's claude pid and says whether a walk started. The in-flight set is
    /// written synchronously, so a skip is known at once, with no sleep.
    private func asks(_ manager: SessionManager, _ id: UUID) -> Bool {
        manager.resolveClaudePID(for: id)
        return manager.claudePIDResolving.contains(id)
    }

    /// Waits for the tab's walk to land (its miss or its pid recorded).
    private func landed(_ manager: SessionManager, _ id: UUID) async throws {
        try await waitUntil("walk landed") { !manager.claudePIDResolving.contains(id) }
    }

    func testAMissBacksOffThirtySecondsAfterTheSpawnGraceUnlessThePidChanges() async throws {
        let host = FakeTerminalHost()
        let manager = manager(host)
        let lookups = Tally()
        manager.claudePidLookup = { _ in lookups.bump(); return nil }
        let s = manager.commission(callsign: "a", cwd: support.path)
        let spawned = try XCTUnwrap(s.spawnedAt)
        var now = spawned.addingTimeInterval(1)
        manager.now = { now }

        // A slow login shell: claude is not up yet, and the first seconds retry every tick.
        XCTAssertTrue(asks(manager, s.id))
        try await landed(manager, s.id)
        now = spawned.addingTimeInterval(2)
        XCTAssertTrue(asks(manager, s.id), "within the spawn grace a miss is retried at once")
        try await landed(manager, s.id)
        XCTAssertNotNil(manager.claudePIDMisses[s.id])

        // Past the grace, the last miss (at 2 s) holds the next walk until 32 s.
        now = spawned.addingTimeInterval(11)
        XCTAssertFalse(asks(manager, s.id), "a miss backs off")
        now = spawned.addingTimeInterval(31)
        XCTAssertFalse(asks(manager, s.id))
        now = spawned.addingTimeInterval(33)
        XCTAssertTrue(asks(manager, s.id), "retried after the back-off")
        try await landed(manager, s.id)
        XCTAssertFalse(asks(manager, s.id), "the next miss backs off too")
        XCTAssertEqual(lookups.value, 3)

        // A new driver pid (the tab relaunched its process) is asked about at once.
        manager.drivers[s.id] = PTYSessionDriver(
            host: host, handle: FakeTerminalHost.Handle(pid: 9999), claudeHome: support,
            session: { nil }, sendPeerMessage: { _, _, _ in })
        XCTAssertTrue(asks(manager, s.id), "a new pid is asked about")
        try await landed(manager, s.id)
        XCTAssertEqual(lookups.value, 4)
    }

    func testASlowLookupNeverOverlapsTheNextTick() async throws {
        let manager = manager()
        let gate = DispatchSemaphore(value: 0)
        let lookups = Tally()
        manager.claudePidLookup = { _ in lookups.bump(); gate.wait(); return 777 }
        let s = manager.commission(callsign: "a", cwd: support.path)

        XCTAssertTrue(asks(manager, s.id))
        try await waitUntil("lookup started") { lookups.value == 1 }
        manager.resolveClaudePID(for: s.id)
        manager.resolveClaudePID(for: s.id)
        gate.signal()
        try await landed(manager, s.id)
        XCTAssertEqual(lookups.value, 1, "one lookup in flight at a time")
        XCTAssertEqual(manager.sessions.first?.claudePID, 777)
        XCTAssertFalse(asks(manager, s.id), "a found pid stays cached")
    }

    /// A walk still running when the tab goes to sleep lands on a tab with no claude: it must
    /// neither give the asleep tab a pid nor record a miss against it.
    func testAWalkLandingAfterSleepIsDropped() async throws {
        let manager = manager()
        let gate = DispatchSemaphore(value: 0)
        manager.claudePidLookup = { _ in gate.wait(); return 777 }
        let s = manager.commission(callsign: "a", cwd: support.path)
        XCTAssertTrue(asks(manager, s.id))
        manager.sleep(s.id)
        XCTAssertEqual(manager.sessions.first?.asleep, true)
        gate.signal()
        try await landed(manager, s.id)
        XCTAssertNil(manager.sessions.first?.claudePID, "the asleep tab has no claude")
        XCTAssertNil(manager.claudePIDMisses[s.id])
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
