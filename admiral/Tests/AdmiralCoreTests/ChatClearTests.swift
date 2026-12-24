import XCTest
@testable import AdmiralCore

/// Clear Chat: hides this tab's conversation (ledger `.cleared`) without touching the agent.
final class ChatClearTests: XCTestCase {
    private var dir: URL!
    private var path: String { dir.appendingPathComponent("t.jsonl").path }
    private let session = "sid-clear"

    override func setUp() {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("clear-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }
    override func tearDown() { try? FileManager.default.removeItem(at: dir) }

    private func ts(_ n: Int) -> String { String(format: "2026-09-21T10:00:%02d.000Z", n) }
    private func line(_ n: Int) -> String {
        #"{"type":"user","timestamp":"\#(ts(n))","message":{"role":"user","content":"prompt \#(n)"}}"#
    }
    private func write(_ lines: [String]) {
        try! (lines.joined(separator: "\n") + "\n").write(toFile: path, atomically: true, encoding: .utf8)
    }
    private func ledgerClear(at n: Int) {
        ChatLedger.append(ChatEvent(ts: ts(n), kind: .cleared), base: dir, session: session)
    }
    private func page() -> ChatHistory.Page {
        ChatHistory.page(base: dir, session: session, transcriptPath: path, before: nil)
    }
    private func live() -> ChatTranscript {
        ChatHistory.live(base: dir, session: session, transcriptPath: path)
    }
    private func texts(_ items: [ChatItem]) -> [String] {
        items.map { if case let .notice(_, text, _) = $0 { return text }; return "\($0.id)" }
    }

    func testLedgerClearHidesEverythingBeforeIt() {
        write((1...7).map(line))
        ledgerClear(at: 5)   // after events 1-5 (ts 5 = the 5th), before 6, 7
        let expected = ["Chat cleared", "-6", "-7"]
        XCTAssertEqual(texts(live().items), expected)
        XCTAssertEqual(texts(page().items), expected)
    }

    func testALaterMirrorMarkerWins() {
        var lines = (1...3).map(line)
        lines.append(#"{"type":"user","timestamp":"\#(ts(8))","admiralCleared":true,"message":{"role":"user","content":"/clear"}}"#)
        lines.append(line(9))
        write(lines)
        ledgerClear(at: 5)
        XCTAssertEqual(texts(live().items).first, ChatHistory.clearedNotice)
        XCTAssertEqual(live().items.count, 2)
        XCTAssertEqual(texts(page().items).first, ChatHistory.clearedNotice)
    }

    func testALaterLedgerClearBeatsAnEarlierMirrorMarker() {
        var lines = (1...2).map(line)
        lines.append(#"{"type":"user","timestamp":"\#(ts(3))","admiralCleared":true,"message":{"role":"user","content":"/clear"}}"#)
        lines += (4...8).map(line)
        write(lines)
        ledgerClear(at: 6)
        XCTAssertEqual(texts(live().items), ["Chat cleared", "-7", "-8"].map { $0 })
        XCTAssertEqual(texts(page().items).first, ChatHistory.chatClearedNotice)
    }

    func testPagingNeverReturnsItemsOlderThanTheCut() throws {
        write((1...7).map(line))
        ledgerClear(at: 5)
        let items = page().items
        XCTAssertFalse(page().hasMore)
        let older = ChatHistory.page(base: dir, session: session, transcriptPath: path, before: items[0].ts)
        XCTAssertTrue(older.items.isEmpty)
        XCTAssertFalse(older.hasMore)
        let beforeNotice = ChatHistory.page(base: dir, session: session, transcriptPath: path, before: ts(5))
        XCTAssertTrue(beforeNotice.items.isEmpty)
    }

    @MainActor
    func testClearChatWritesNoTranscriptAndCallsNoDriver() async throws {
        write((1...3).map(line))
        let host = FakeTerminalHost()
        let manager = SessionManager(host: host, claudeHome: dir, executablePath: "/bin/echo", supportDir: dir)
        let s = AgentSession(callsign: "a", cwd: "/tmp", claudeSessionID: session,
                             transcriptPath: path, status: .idle)
        manager.register(s, handle: FakeTerminalHost.Handle(pid: 1))
        manager.refreshChat(s.id)
        try await waitUntil { manager.chats[s.id]?.items.count == 3 }
        let before = try Data(contentsOf: URL(fileURLWithPath: path))

        manager.clearChat(s.id)
        XCTAssertNil(manager.chats[s.id])
        XCTAssertNil(manager.chatAnchors[s.id])
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: path)), before, "transcript untouched")
        XCTAssertTrue(host.sent.isEmpty, "nothing reaches the agent")
        XCTAssertEqual(ChatLedger.read(base: dir, session: session).map(\.kind), [.cleared])

        manager.refreshChat(s.id)
        try await waitUntil { manager.chats[s.id]?.items.count == 1 }
        XCTAssertEqual(texts(manager.chats[s.id]!.items), ["Chat cleared"])
    }

    private func waitUntil(_ cond: @escaping () -> Bool) async throws {
        for _ in 0..<200 where !cond() { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertTrue(cond(), "condition not met in time")
    }
}
