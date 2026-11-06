import XCTest
@testable import AdmiralCore

@MainActor
final class SessionActivityTests: XCTestCase {
    func testActivityIsReadFromTheTabsTranscriptAndFollowsIt() async throws {
        let fm = FileManager.default
        let support = fm.temporaryDirectory.appendingPathComponent("act-\(UUID().uuidString)")
        try fm.createDirectory(at: support, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: support) }
        let transcript = support.appendingPathComponent("t.jsonl")
        func write(_ ids: [String]) throws {
            let lines = ids.map { id in
                #"{"type":"assistant","timestamp":"2026-09-21T10:00:00.000Z","message":{"role":"assistant","#
                    + #""content":[{"type":"tool_use","id":"\#(id)","name":"Bash","input":{"command":"ls"}}]}}"#
            }
            try (lines.joined(separator: "\n") + "\n").write(to: transcript, atomically: true, encoding: .utf8)
        }
        try write(["t1"])
        let manager = SessionManager(host: FakeTerminalHost(), claudeHome: support,
                                     executablePath: "/bin/echo", supportDir: support)
        let s = AgentSession(callsign: "a", cwd: "/tmp", claudeSessionID: "sid-a",
                             transcriptPath: transcript.path, status: .idle)
        manager.register(s)

        manager.refreshActivity(s.id)
        try await waitUntil { manager.activity[s.id]?.map(\.id) == ["t1"] }
        try write(["t1", "t2"])
        manager.refreshActivity(s.id)
        try await waitUntil { manager.activity[s.id]?.map(\.id) == ["t2", "t1"] }
    }

    private func waitUntil(_ cond: @escaping () -> Bool) async throws {
        for _ in 0..<100 where !cond() { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertTrue(cond(), "condition not met in time")
    }
}
