import Combine
import XCTest
@testable import AdmiralCore

/// An idle Admiral must not redraw: the per-tick refreshes publish only what changed, read only
/// what changed, and only ask the process tree about tabs that have a claude to find.
@MainActor
final class SessionManagerIdleTests: XCTestCase {
    var support: URL!

    override func setUp() async throws {
        try await super.setUp()
        support = FileManager.default.temporaryDirectory.appendingPathComponent("idle-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: support)
    }

    func manager(_ host: FakeTerminalHost? = nil) -> SessionManager {
        SessionManager(host: host ?? FakeTerminalHost(), claudeHome: support, executablePath: "/bin/echo",
                       supportDir: support)
    }

    func waitUntil(_ what: String = "condition", _ cond: @escaping () -> Bool) async throws {
        for _ in 0..<300 where !cond() { try await Task.sleep(nanoseconds: 5_000_000) }
        XCTAssertTrue(cond(), "timed out waiting for \(what)")
    }

    /// Lets in-flight off-main work land.
    func drain() async throws {
        for _ in 0..<10 { try await Task.sleep(nanoseconds: 5_000_000) }
    }

    // MARK: - 1. update publishes only a real change

    func testAnUpdateThatChangesNothingDoesNotPublish() {
        let manager = manager()
        let s = AgentSession(callsign: "a", cwd: "/tmp", status: .idle)
        manager.register(s)
        var willChange = 0
        var sessionsPublished = 0
        let a = manager.objectWillChange.sink { willChange += 1 }
        let b = manager.$sessions.dropFirst().sink { _ in sessionsPublished += 1 }
        defer { a.cancel(); b.cancel() }

        manager.update(s.id) { $0.status = .idle }
        manager.applyStatus(.idle, to: s.id)
        XCTAssertEqual(willChange, 0, "nothing changed: no redraw")
        XCTAssertEqual(sessionsPublished, 0)

        manager.applyStatus(.busy, to: s.id)
        XCTAssertEqual(willChange, 1, "a real change publishes once")
        XCTAssertEqual(sessionsPublished, 1)
        XCTAssertEqual(manager.sessions.first?.status, .busy)
    }
}

final class Tally: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    var value: Int { lock.withLock { count } }
    func bump() { lock.withLock { count += 1 } }
}
