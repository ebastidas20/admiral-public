import XCTest
@testable import AdmiralCore

/// The live chat reads only the transcript's tail, and keeps each line's identity (`id` =
/// -(absolute line number)) exactly as a full read would.
final class ChatHistoryTailTests: XCTestCase {
    private var dir: URL!
    private var path: String { dir.appendingPathComponent("t.jsonl").path }

    override func setUp() {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("tail-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }
    override func tearDown() { try? FileManager.default.removeItem(at: dir) }

    /// Transcript-shaped lines: a prompt and an answer, alternating, each unique.
    private func line(_ n: Int, padding: Int = 120) -> String {
        let pad = String(repeating: "x", count: padding)
        let ts = String(format: "2026-09-21T10:%02d:%02d.000Z", (n / 60) % 60, n % 60)
        return n % 2 == 0
            ? #"{"type":"user","timestamp":"\#(ts)","message":{"role":"user","content":"prompt \#(n) \#(pad)"}}"#
            : #"{"type":"assistant","timestamp":"\#(ts)","message":{"role":"assistant","#
                + #""content":[{"type":"text","text":"answer \#(n) \#(pad)"}]}}"#
    }
    private func write(_ text: String) { try! text.write(toFile: path, atomically: true, encoding: .utf8) }
    private func append(_ text: String) {
        let handle = FileHandle(forWritingAtPath: path)!
        handle.seekToEndOfFile()
        handle.write(Data(text.utf8))
        try! handle.close()
    }
    private func lines(_ range: ClosedRange<Int>) -> [String] { range.map { line($0) } }

    /// What the old full read yields for the given lines (1-based, as in the file).
    private func fullReadEvents(_ all: [String], from first: Int) -> [ChatEvent] {
        ChatHistory.transcriptEvents(lines: all[(first - 1)...], firstLine: first)
    }

    func testTailOf2000LinesIsTheLast800WithTheirAbsoluteLineNumbers() throws {
        let all = lines(1...2000)
        write(all.joined(separator: "\n") + "\n")
        XCTAssertGreaterThan(try FileManager.default.attributesOfItem(atPath: path)[.size] as! Int,
                             256 * 1024, "the file must span several chunks")

        let tail = try XCTUnwrap(ChatHistory.tailLines(path: path, count: 800))
        XCTAssertEqual(tail.firstLine, 1201)
        XCTAssertEqual(tail.lines.map(String.init), Array(all[1200...]))

        let expected = fullReadEvents(all, from: 1201)
        XCTAssertEqual(expected.count, 800)
        XCTAssertEqual(ChatHistory.transcriptEvents(path: path, tail: 800), expected)
        // With the line-count cache, the same events.
        let counted = try XCTUnwrap(ChatHistory.LineCount.counting(path: path, from: nil))
        XCTAssertEqual(counted.newlines, 2000)
        XCTAssertEqual(ChatHistory.transcriptEvents(path: path, tail: 800, lineCount: counted), expected)
    }

    func testAFileWithoutATrailingNewlineKeepsItsLastLine() throws {
        let all = lines(1...2000)
        write(all.joined(separator: "\n"))
        let tail = try XCTUnwrap(ChatHistory.tailLines(path: path, count: 800))
        XCTAssertEqual(tail.firstLine, 1201)
        XCTAssertEqual(tail.lines.last.map(String.init), all.last)
        XCTAssertEqual(ChatHistory.transcriptEvents(path: path, tail: 800), fullReadEvents(all, from: 1201))
        let counted = try XCTUnwrap(ChatHistory.LineCount.counting(path: path, from: nil))
        XCTAssertEqual(ChatHistory.transcriptEvents(path: path, tail: 800, lineCount: counted),
                       fullReadEvents(all, from: 1201))
    }

    func testAFileShorterThanTheTailIsReadWhole() throws {
        let all = lines(1...10)
        write(all.joined(separator: "\n") + "\n")
        let tail = try XCTUnwrap(ChatHistory.tailLines(path: path, count: 800))
        XCTAssertEqual(tail.firstLine, 1)
        XCTAssertEqual(tail.lines.map(String.init), all)
        XCTAssertEqual(ChatHistory.transcriptEvents(path: path, tail: 800), fullReadEvents(all, from: 1))
    }

    func testAnEmptyFileHasNoLines() throws {
        write("")
        let tail = try XCTUnwrap(ChatHistory.tailLines(path: path, count: 800))
        XCTAssertEqual(tail.lines, [])
        XCTAssertEqual(tail.firstLine, 1)
        XCTAssertEqual(ChatHistory.transcriptEvents(path: path, tail: 800), [])
        XCTAssertNil(ChatHistory.tailLines(path: dir.appendingPathComponent("missing").path, count: 1))
    }

    func testALastLineLongerThanAChunkIsReadWhole() throws {
        let all = lines(1...5) + [line(6, padding: 300 * 1024)]
        write(all.joined(separator: "\n") + "\n")
        let tail = try XCTUnwrap(ChatHistory.tailLines(path: path, count: 2))
        XCTAssertEqual(tail.firstLine, 5)
        XCTAssertEqual(tail.lines.map(String.init), Array(all[4...]))
        XCTAssertEqual(ChatHistory.transcriptEvents(path: path, tail: 2), fullReadEvents(all, from: 5))
    }

    /// The cache counts only the appended bytes when the file grew, and from scratch when it
    /// shrank or was replaced; either way it agrees with a count from nothing.
    func testTheLineCountFollowsGrowthShrinkageAndReplacement() throws {
        write(lines(1...100).joined(separator: "\n") + "\n")
        let first = try XCTUnwrap(ChatHistory.LineCount.counting(path: path, from: nil))
        XCTAssertEqual(first.newlines, 100)

        append(lines(101...150).joined(separator: "\n") + "\n")
        let grown = try XCTUnwrap(ChatHistory.LineCount.counting(path: path, from: first))
        XCTAssertEqual(grown.newlines, 150)
        // Proof that growth counts only the tail: a cache that lies about the head carries the lie.
        var lying = first
        lying.newlines = 1000
        XCTAssertEqual(ChatHistory.LineCount.counting(path: path, from: lying)?.newlines, 1050)

        write(lines(1...20).joined(separator: "\n") + "\n")   // replaced (and shorter)
        XCTAssertEqual(ChatHistory.LineCount.counting(path: path, from: grown)?.newlines, 20)

        // Replaced by a LONGER file: a new inode, so a recount, not an append.
        let short = try XCTUnwrap(ChatHistory.LineCount.counting(path: path, from: nil))
        write(lines(1...300).joined(separator: "\n") + "\n")
        var stale = short
        stale.newlines = 1000
        XCTAssertEqual(ChatHistory.LineCount.counting(path: path, from: stale)?.newlines, 300)
    }

    /// A tail read through the cache reads only what the count covered, so a line appended in
    /// between can't shift the numbering.
    func testTheTailStopsWhereTheCountStopped() throws {
        let all = lines(1...2000)
        write(all.joined(separator: "\n") + "\n")
        let counted = try XCTUnwrap(ChatHistory.LineCount.counting(path: path, from: nil))
        append(line(2001) + "\n")
        let tail = try XCTUnwrap(ChatHistory.tailLines(path: path, count: 800, lineCount: counted))
        XCTAssertEqual(tail.firstLine, 1201)
        XCTAssertEqual(tail.lines.last.map(String.init), all.last)
    }
}

/// `refreshChat` reads only when the transcript or the ledger changed.
@MainActor
final class SessionChatRefreshTests: XCTestCase {
    func testRefreshChatSkipsTheReadWhenNothingChanged() async throws {
        let fm = FileManager.default
        let support = fm.temporaryDirectory.appendingPathComponent("chatref-\(UUID().uuidString)")
        try fm.createDirectory(at: support, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: support) }
        let transcript = support.appendingPathComponent("t.jsonl")
        let prompt = #"{"type":"user","timestamp":"2026-09-21T10:00:00.000Z","#
            + #""message":{"role":"user","content":"hello"}}"#
        try (prompt + "\n").write(to: transcript, atomically: true, encoding: .utf8)

        let manager = SessionManager(host: FakeTerminalHost(), claudeHome: support,
                                     executablePath: "/bin/echo", supportDir: support)
        let reads = Counter()
        let real = manager.liveChatRead
        manager.liveChatRead = { request in
            reads.bump()
            return real(request)
        }
        let s = AgentSession(callsign: "a", cwd: "/tmp", claudeSessionID: "sid-a",
                             transcriptPath: transcript.path, status: .idle)
        manager.register(s)

        manager.refreshChat(s.id)
        try await waitUntil { manager.chats[s.id]?.items.count == 1 }
        try await settle(manager, s.id)
        XCTAssertEqual(reads.value, 1)

        manager.refreshChat(s.id)
        try await settle(manager, s.id)
        XCTAssertEqual(reads.value, 1, "nothing changed: no read")

        let handle = try FileHandle(forWritingTo: transcript)
        handle.seekToEndOfFile()
        handle.write(Data((prompt.replacingOccurrences(of: "hello", with: "again") + "\n").utf8))
        try handle.close()
        manager.refreshChat(s.id)
        try await waitUntil { manager.chats[s.id]?.items.count == 2 }
        try await settle(manager, s.id)
        XCTAssertEqual(reads.value, 2)

        // A ledger write must still refresh.
        ChatLedger.append(ChatEvent(ts: "2026-09-21T10:01:00.000Z", kind: .resolved), base: support, session: "sid-a")
        manager.refreshChat(s.id)
        try await settle(manager, s.id)
        XCTAssertEqual(reads.value, 3)
    }

    /// A tab deleted while its read is in flight keeps nothing from that read.
    func testAReadLandingAfterTheTabWasDeletedIsDropped() async throws {
        let fm = FileManager.default
        let support = fm.temporaryDirectory.appendingPathComponent("chatdel-\(UUID().uuidString)")
        try fm.createDirectory(at: support, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: support) }
        let transcript = support.appendingPathComponent("t.jsonl")
        try (#"{"type":"user","timestamp":"2026-09-21T10:00:00.000Z","message":{"role":"user","content":"hi"}}"#
            + "\n").write(to: transcript, atomically: true, encoding: .utf8)
        let manager = SessionManager(host: FakeTerminalHost(), claudeHome: support,
                                     executablePath: "/bin/echo", supportDir: support)
        let gate = DispatchSemaphore(value: 0)
        let real = manager.liveChatRead
        manager.liveChatRead = { request in
            gate.wait()
            return real(request)
        }
        let s = AgentSession(callsign: "a", cwd: "/tmp", claudeSessionID: "sid-d",
                             transcriptPath: transcript.path, status: .idle)
        manager.register(s)

        manager.refreshChat(s.id)
        XCTAssertTrue(manager.isRefreshingChat(s.id))
        manager.delete(s.id)
        gate.signal()
        try await settle(manager, s.id)
        XCTAssertNil(manager.chats[s.id])
        XCTAssertNil(manager.chatStamps[s.id])
        XCTAssertNil(manager.transcriptLineCounts[transcript.path])
    }

    /// A tab whose transcript moves to another file forgets the old file's line count.
    func testAMovedTranscriptForgetsTheOldLineCount() async throws {
        let fm = FileManager.default
        let support = fm.temporaryDirectory.appendingPathComponent("chatmove-\(UUID().uuidString)")
        let cwd = support.appendingPathComponent("work")
        try fm.createDirectory(at: cwd, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: support) }
        let line = #"{"type":"user","timestamp":"2026-09-21T10:00:00.000Z","message":{"role":"user","content":"hi"}}"#
        let fallback = support.appendingPathComponent("fallback.jsonl")
        try (line + "\n").write(to: fallback, atomically: true, encoding: .utf8)
        let manager = SessionManager(host: FakeTerminalHost(), claudeHome: support,
                                     executablePath: "/bin/echo", supportDir: support)
        let s = AgentSession(callsign: "a", cwd: cwd.path, claudeSessionID: "sid-m", spawnedAt: Date(),
                             transcriptPath: fallback.path, status: .idle)
        manager.register(s)
        manager.refreshChat(s.id)
        try await settle(manager, s.id)
        XCTAssertNotNil(manager.transcriptLineCounts[fallback.path])

        let projectDir = support.appendingPathComponent("projects")
            .appendingPathComponent(TranscriptLocator.encodeProjectDir(cwd.path))
        try fm.createDirectory(at: projectDir, withIntermediateDirectories: true)
        let exact = projectDir.appendingPathComponent("sid-m.jsonl")
        try (line + "\n").write(to: exact, atomically: true, encoding: .utf8)
        manager.resolveTranscript(for: s.id)
        try await waitUntil { manager.sessions.first?.transcriptPath != fallback.path }
        XCTAssertNil(manager.transcriptLineCounts[fallback.path])
    }

    /// Waits for any in-flight refresh to land.
    private func settle(_ manager: SessionManager, _ id: UUID) async throws {
        try await waitUntil { !manager.isRefreshingChat(id) }
    }

    private func waitUntil(_ cond: @escaping () -> Bool) async throws {
        for _ in 0..<200 where !cond() { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertTrue(cond(), "condition not met in time")
    }
}

private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    var value: Int { lock.withLock { count } }
    func bump() { lock.withLock { count += 1 } }
}
