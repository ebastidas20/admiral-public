import Combine
import XCTest
@testable import AdmiralCore

/// `refreshConversation` reads only a changed transcript and publishes only a changed conversation.
extension SessionManagerIdleTests {
    func testRefreshConversationReadsOnlyWhenTheTranscriptChanged() async throws {
        let transcript = support.appendingPathComponent("t.jsonl")
        let turn = #"{"type":"user","message":{"role":"user","content":"hello"}}"#
        try (turn + "\n").write(to: transcript, atomically: true, encoding: .utf8)
        let manager = manager()
        let reads = Tally()
        let real = manager.conversationRead
        manager.conversationRead = { path in
            reads.bump()
            return real(path)
        }
        let s = AgentSession(callsign: "a", cwd: "/tmp", transcriptPath: transcript.path, status: .idle)
        manager.register(s)

        manager.refreshConversation(s.id)
        try await waitUntil("first read") { manager.conversations[s.id]?.turns.count == 1 }
        XCTAssertEqual(reads.value, 1)

        var willChange = 0
        let watch = manager.objectWillChange.sink { willChange += 1 }
        defer { watch.cancel() }
        manager.refreshConversation(s.id)
        try await drain()
        XCTAssertEqual(reads.value, 1, "unchanged transcript: no read")
        XCTAssertEqual(willChange, 0, "unchanged transcript: no publish")

        let handle = try FileHandle(forWritingTo: transcript)
        handle.seekToEndOfFile()
        handle.write(Data((turn.replacingOccurrences(of: "hello", with: "again") + "\n").utf8))
        try handle.close()
        manager.refreshConversation(s.id)
        try await waitUntil("re-read") { manager.conversations[s.id]?.turns.count == 2 }
        XCTAssertEqual(reads.value, 2, "a changed transcript is read again")
    }

    /// The same parse publishes nothing, even when the file was touched.
    func testRefreshConversationAssignsOnlyADifferentConversation() async throws {
        let transcript = support.appendingPathComponent("t.jsonl")
        try (#"{"type":"user","message":{"role":"user","content":"hello"}}"# + "\n")
            .write(to: transcript, atomically: true, encoding: .utf8)
        let manager = manager()
        let s = AgentSession(callsign: "a", cwd: "/tmp", transcriptPath: transcript.path, status: .idle)
        manager.register(s)
        manager.refreshConversation(s.id)
        try await waitUntil("first read") { manager.conversations[s.id]?.turns.count == 1 }

        var willChange = 0
        let watch = manager.objectWillChange.sink { willChange += 1 }
        defer { watch.cancel() }
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(60)],
                                              ofItemAtPath: transcript.path)
        let reads = Tally()
        let real = manager.conversationRead
        manager.conversationRead = { path in
            reads.bump()
            return real(path)
        }
        manager.refreshConversation(s.id)
        try await waitUntil("re-read") { reads.value == 1 }
        try await drain()
        XCTAssertEqual(willChange, 0, "same conversation: no publish")
    }
}
