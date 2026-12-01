import XCTest
@testable import AdmiralCore

/// The live window anchored to the loaded history: everything after it, so nothing falls
/// between the two however much the agent writes.
final class ChatHistoryAnchorTests: XCTestCase {
    private var dir: URL!
    private var path: String { dir.appendingPathComponent("t.jsonl").path }
    private let session = "sid-anchor"

    override func setUp() {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("anchor-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }
    override func tearDown() { try? FileManager.default.removeItem(at: dir) }

    private func ts(_ n: Int) -> String {
        String(format: "2026-09-21T%02d:%02d:%02d.000Z", 10 + n / 3600, (n / 60) % 60, n % 60)
    }
    /// A prompt or an answer, alternating, each unique; `at` overrides its time.
    private func line(_ n: Int, at time: String? = nil) -> String {
        let ts = time ?? ts(n)
        return n % 2 == 0
            ? #"{"type":"user","timestamp":"\#(ts)","message":{"role":"user","content":"prompt \#(n)"}}"#
            : #"{"type":"assistant","timestamp":"\#(ts)","message":{"role":"assistant","#
                + #""content":[{"type":"text","text":"answer \#(n)"}]}}"#
    }
    private func write(_ range: ClosedRange<Int>) {
        try! (range.map { line($0) }.joined(separator: "\n") + "\n").write(toFile: path, atomically: true,
                                                                            encoding: .utf8)
    }
    private func append(_ text: String) {
        let handle = FileHandle(forWritingAtPath: path)!
        handle.seekToEndOfFile()
        handle.write(Data(text.utf8))
        try! handle.close()
    }
    private func page() -> ChatHistory.Page {
        ChatHistory.page(base: dir, session: session, transcriptPath: path, before: nil)
    }
    private func live(after anchor: String?) -> ChatTranscript {
        ChatHistory.live(base: dir, session: session, transcriptPath: path, after: anchor)
    }
    /// Transcript items are id'd -(line number).
    private func ids(_ range: ClosedRange<Int>) -> [Int] { range.map { -$0 } }

    func testAnchoredLiveIsEverythingAfterTheLoadedHistory() throws {
        write(1...40)
        let history = page()
        XCTAssertEqual(history.items.map(\.id), ids(11...40))
        let anchor = try XCTUnwrap(history.items.last?.ts)

        append((41...140).map { line($0) }.joined(separator: "\n") + "\n")
        let chat = live(after: anchor)
        // From the anchor's own item on (an item at the anchor's time is never skipped; `merged` drops the
        // history copy), and every new one, not the newest 30.
        XCTAssertEqual(chat.items.map(\.id), ids(40...140))

        let shown = ChatHistory.merged(history: history.items, live: chat.items)
        XCTAssertEqual(shown.map(\.id), ids(11...140), "each event exactly once, in order")
    }

    func testNoAnchorIsTheNewest30() {
        write(1...140)
        XCTAssertEqual(live(after: nil).items.map(\.id), ids(111...140))
        XCTAssertEqual(live(after: nil), ChatHistory.live(base: dir, session: session, transcriptPath: path))
    }

    func testAnAnchorOlderThanTheTailStillYieldsEveryLaterEvent() {
        write(1...2000)
        XCTAssertEqual(live(after: ts(100)).items.map(\.id), ids(100...2000))
    }

    /// An event written later at the very time of the history's newest item is neither lost nor
    /// shown twice.
    func testAnEventSharingTheAnchorsTimeIsKeptOnce() throws {
        write(1...40)
        let history = page()
        let anchor = try XCTUnwrap(history.items.last?.ts)
        XCTAssertEqual(anchor, ts(40))

        append(line(41, at: ts(40)) + "\n" + line(42) + "\n")
        let shown = ChatHistory.merged(history: history.items, live: live(after: anchor).items)
        XCTAssertEqual(shown.map(\.id), ids(11...42))
    }
}

/// `refreshChat` reads with the tab's anchor, and a new anchor is a new read.
@MainActor
final class SessionChatAnchorTests: XCTestCase {
    func testSettingTheAnchorRereadsAndNilRestoresTheNewest30() async throws {
        let fm = FileManager.default
        let support = fm.temporaryDirectory.appendingPathComponent("chatanchor-\(UUID().uuidString)")
        try fm.createDirectory(at: support, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: support) }
        let transcript = support.appendingPathComponent("t.jsonl")
        let lines = (1...100).map { n in
            let ts = String(format: "2026-09-21T10:%02d:%02d.000Z", n / 60, n % 60)
            return #"{"type":"user","timestamp":"\#(ts)","message":{"role":"user","content":"p\#(n)"}}"#
        }
        try (lines.joined(separator: "\n") + "\n").write(to: transcript, atomically: true, encoding: .utf8)

        let manager = SessionManager(host: FakeTerminalHost(), claudeHome: support,
                                     executablePath: "/bin/echo", supportDir: support)
        let s = AgentSession(callsign: "a", cwd: "/tmp", claudeSessionID: "sid-an",
                             transcriptPath: transcript.path, status: .idle)
        manager.register(s)

        manager.refreshChat(s.id)
        try await waitUntil { manager.chats[s.id]?.items.count == 30 }
        try await settle(manager, s.id)

        // Files unchanged; the anchor alone forces the read.
        manager.setChatAnchor(s.id, ts: "2026-09-21T10:00:50.000Z")
        manager.refreshChat(s.id)
        try await waitUntil { manager.chats[s.id]?.items.count == 51 }
        XCTAssertEqual(manager.chats[s.id]?.items.first?.id, -50)
        try await settle(manager, s.id)

        manager.setChatAnchor(s.id, ts: nil)
        manager.refreshChat(s.id)
        try await waitUntil { manager.chats[s.id]?.items.count == 30 }
        XCTAssertEqual(manager.chats[s.id]?.items.first?.id, -71)
        try await settle(manager, s.id)

        manager.setChatAnchor(s.id, ts: "2026-09-21T10:00:50.000Z")
        manager.delete(s.id)
        XCTAssertNil(manager.chatAnchors[s.id], "a deleted tab forgets its anchor")
    }

    private func settle(_ manager: SessionManager, _ id: UUID) async throws {
        try await waitUntil { !manager.isRefreshingChat(id) }
    }

    private func waitUntil(_ cond: @escaping () -> Bool) async throws {
        for _ in 0..<200 where !cond() { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertTrue(cond(), "condition not met in time")
    }
}
