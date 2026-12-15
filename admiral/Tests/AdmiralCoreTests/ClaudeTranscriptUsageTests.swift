import XCTest
@testable import AdmiralCore

/// A Claude (PTY) tab's context and per-turn tokens, read from its transcript. Synthetic lines
/// with the keys Claude Code writes (`message.id`, `message.model`, `message.usage`,
/// `isSidechain`, `system`/`turn_duration`).
final class ClaudeTranscriptUsageTests: XCTestCase {
    private func prompt(_ text: String, at ts: String) -> String {
        #"{"type":"user","isSidechain":false,"timestamp":"\#(ts)","message":{"role":"user","content":"\#(text)"}}"#
    }
    private func assistant(_ id: String, _ model: String, input: Int, write: Int, read: Int, output: Int,
                           text: String? = nil, sidechain: Bool = false, at ts: String) -> String {
        let content = text.map { #"[{"type":"text","text":"\#($0)"}]"# }
            ?? #"[{"type":"tool_use","id":"t-\#(id)","name":"Read","input":{}}]"#
        return #"{"type":"assistant","isSidechain":\#(sidechain),"timestamp":"\#(ts)","message":{"id":"\#(id)","#
            + #""model":"\#(model)","role":"assistant","content":\#(content),"usage":{"input_tokens":\#(input),"#
            + #""cache_creation_input_tokens":\#(write),"cache_read_input_tokens":\#(read),"#
            + #""output_tokens":\#(output),"service_tier":"standard"}}}"#
    }
    private func toolResult(at ts: String) -> String {
        #"{"type":"user","isSidechain":false,"timestamp":"\#(ts)","message":{"role":"user","#
            + #""content":[{"type":"tool_result","tool_use_id":"t","content":"ok"}]}}"#
    }
    private func turnDuration(at ts: String) -> String {
        #"{"type":"system","subtype":"turn_duration","durationMs":3434,"isSidechain":false,"isMeta":false,"#
            + #""timestamp":"\#(ts)"}"#
    }

    /// One turn: an Opus message written as two lines (same id, same usage), a second Opus
    /// message, a subagent's line, and a Haiku message.
    private var turn: [String] {
        [
            prompt("Fix the build", at: "2026-12-15T13:00:00.000Z"),
            assistant("msg_a", "claude-opus-5-5", input: 2, write: 100, read: 1_000, output: 50, text: "Looking.",
                      at: "2026-12-15T13:00:01.000Z"),
            assistant("msg_a", "claude-opus-5-5", input: 2, write: 100, read: 1_000, output: 50,
                      at: "2026-12-15T13:00:01.100Z"),
            toolResult(at: "2026-12-15T13:00:02.000Z"),
            assistant("msg_s", "claude-haiku-5", input: 90_000, write: 0, read: 0, output: 900, text: "sub",
                      sidechain: true, at: "2026-12-15T13:00:02.500Z"),
            assistant("msg_b", "claude-opus-5-5", input: 3, write: 0, read: 1_200, output: 20, text: "Fixed.",
                      at: "2026-12-15T13:00:03.000Z"),
            assistant("msg_c", "claude-haiku-5", input: 500, write: 0, read: 0, output: 10, text: "Title",
                      at: "2026-12-15T13:00:03.500Z"),
            turnDuration(at: "2026-12-15T13:00:04.000Z"),
        ]
    }

    private func usageEvents(_ lines: [String]) -> [ChatEvent] {
        ChatHistory.transcriptEvents(lines: lines, firstLine: 1).filter { $0.kind == .usage }
    }

    func testATurnsTokensAreItsMessagesDedupedByIdAndGroupedByModel() throws {
        let events = usageEvents(turn)
        XCTAssertEqual(events.count, 1)
        let t = try XCTUnwrap(events.first?.tokens)
        XCTAssertEqual(events.first?.ts, "2026-12-15T13:00:04.000Z", "at the turn's end, after its reply")
        XCTAssertEqual(t.byModel.map(\.model), ["claude-opus-5-5", "claude-haiku-5"], "largest first")
        let opus = t.byModel[0]
        // msg_a once (1152), msg_b (1223); the subagent's line not at all.
        XCTAssertEqual(opus.total, 2_375)
        XCTAssertEqual(opus.input, 5)
        XCTAssertEqual(opus.output, 70)
        XCTAssertEqual(opus.cacheRead, 2_200)
        XCTAssertEqual(opus.cacheWrite, 100)
        XCTAssertEqual(t.byModel[1].total, 510)
        XCTAssertEqual(t.total, 2_885, "the sum of the rows")
        XCTAssertEqual(t.output, 80)
        XCTAssertEqual(t.cacheRead, 2_200)
        XCTAssertEqual(t.input, 505)
        XCTAssertEqual(t.cacheWrite, 100)
        // The usage item folds after the reply.
        guard case .usage? = ChatFolder.fold(ChatHistory.transcriptEvents(lines: turn, firstLine: 1)).items.last
        else { return XCTFail("no usage item last") }
    }

    func testEachTurnCountsOnlyItsOwnMessages() {
        let second = [
            prompt("And the tests", at: "2026-12-15T13:01:00.000Z"),
            assistant("msg_d", "claude-opus-5-5", input: 1, write: 0, read: 2_000, output: 9, text: "Done.",
                      at: "2026-12-15T13:01:01.000Z"),
            turnDuration(at: "2026-12-15T13:01:02.000Z"),
        ]
        let events = usageEvents(turn + second)
        XCTAssertEqual(events.map { $0.tokens?.total }, [2_885, 2_010])
    }

    /// A page that starts inside a turn has not seen its prompt: nothing for that turn, never a
    /// partial sum.
    func testATurnWhosePromptIsNotInTheReadMakesNoRow() {
        XCTAssertTrue(usageEvents(Array(turn.dropFirst(2))).isEmpty)
        XCTAssertTrue(usageEvents([turnDuration(at: "2026-12-15T13:00:04.000Z")]).isEmpty)
    }

    /// The accepted page-boundary gap: a read that starts after a turn's prompt gives that turn no
    /// row, while the next whole turn in the same read gets its own.
    func testOnlyTheTurnThatStraddlesTheReadsStartLosesItsRow() {
        let next = [
            prompt("And the tests", at: "2026-12-15T13:01:00.000Z"),
            assistant("msg_d", "claude-opus-5-5", input: 1, write: 0, read: 2_000, output: 9, text: "Done.",
                      at: "2026-12-15T13:01:01.000Z"),
            turnDuration(at: "2026-12-15T13:01:02.000Z"),
        ]
        XCTAssertEqual(usageEvents(Array(turn.dropFirst(1)) + next).map { $0.tokens?.total }, [2_010])
    }

    /// A tool result comes back as a user line mid-turn: it is not a prompt, so the sum goes on.
    func testAToolResultIsNotAPromptAndKeepsTheTurnsSum() {
        let lines = [
            prompt("Fix the build", at: "2026-12-15T13:00:00.000Z"),
            assistant("msg_a", "claude-opus-5-5", input: 2, write: 100, read: 1_000, output: 50,
                      at: "2026-12-15T13:00:01.000Z"),
            toolResult(at: "2026-12-15T13:00:02.000Z"),
            assistant("msg_b", "claude-opus-5-5", input: 3, write: 0, read: 1_200, output: 20, text: "Fixed.",
                      at: "2026-12-15T13:00:03.000Z"),
            turnDuration(at: "2026-12-15T13:00:04.000Z"),
        ]
        XCTAssertEqual(usageEvents(lines).map { $0.tokens?.total }, [1_152 + 1_223], "both messages, one turn")
    }

    /// A turn's end closes it: a later `turn_duration` with no prompt between (a wake on a task's
    /// notification, a second stop) never shows the same turn's tokens again.
    func testATurnEndClosesTheTurn() {
        let wake = [
            assistant("msg_w", "claude-opus-5-5", input: 1, write: 0, read: 3_000, output: 4, text: "Noted.",
                      at: "2026-12-15T13:05:00.000Z"),
            turnDuration(at: "2026-12-15T13:05:01.000Z"),
        ]
        XCTAssertEqual(usageEvents(turn + wake).map { $0.tokens?.total }, [2_885])
    }

    func testATurnEndWithNoMessagesMakesNoRow() {
        XCTAssertTrue(usageEvents([prompt("hi", at: "2026-12-15T13:00:00.000Z"),
                                   turnDuration(at: "2026-12-15T13:00:01.000Z")]).isEmpty)
    }

    // MARK: - Context

    private func obj(_ line: String) -> [String: Any] {
        (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any] ?? [:]
    }

    func testContextIsTheLastRequestsInputSide() throws {
        let c = try XCTUnwrap(ClaudeTranscriptUsage.context(obj(turn[5])))
        XCTAssertEqual(c.used, 3 + 0 + 1_200, "input + cache read + cache creation, never output")
        XCTAssertEqual(c.size, 0, "a claude transcript never says the window size")
        XCTAssertEqual(c.model, "claude-opus-5-5")
        XCTAssertEqual(c.asOf, ChatHistory.date("2026-12-15T13:00:03.000Z"))
        XCTAssertNil(ClaudeTranscriptUsage.context(obj(turn[4])), "a subagent's line is not this conversation")
        XCTAssertNil(ClaudeTranscriptUsage.context(obj(turn[0])), "a prompt carries no usage")
        let synthetic = assistant("x", "<synthetic>", input: 0, write: 0, read: 0, output: 0, text: "API Error",
                                  at: "2026-12-15T13:00:05.000Z")
        XCTAssertNil(ClaudeTranscriptUsage.context(obj(synthetic)), "a synthetic message is no request")
    }

    /// A side-model request (another model, under 10% of the last main reading: a Haiku title or
    /// summary call) is not the conversation's context; the chip must not flicker down to it.
    func testASideModelRequestIsNotTheContext() {
        let main = ContextUsage(used: 458_000, size: 0, model: "claude-opus-5-5")
        XCTAssertFalse(ClaudeTranscriptUsage.replaces(main, with: ContextUsage(used: 1_200, size: 0,
                                                                               model: "claude-haiku-5")))
        XCTAssertTrue(ClaudeTranscriptUsage.replaces(main, with: ContextUsage(used: 50_000, size: 0,
                                                                              model: "claude-haiku-5")),
                      "a real switch to another model (10% or more) is a reading")
        XCTAssertTrue(ClaudeTranscriptUsage.replaces(main, with: ContextUsage(used: 1_200, size: 0,
                                                                              model: "claude-opus-5-5")),
                      "the same model dropping (a compaction, /clear) is a reading")
        XCTAssertTrue(ClaudeTranscriptUsage.replaces(nil, with: main))
        var folder = TranscriptBackgroundFolder(transcriptPath: "/nonexistent")
        folder.fold(Data([
            assistant("m1", "claude-opus-5-5", input: 2, write: 8_000, read: 450_000, output: 3, text: "a",
                      at: "2026-12-15T13:00:01.000Z"),
            assistant("m2", "claude-haiku-5", input: 1_200, write: 0, read: 0, output: 9, text: "Title",
                      at: "2026-12-15T13:00:02.000Z"),
        ].map { $0 + "\n" }.joined().utf8))
        XCTAssertEqual(folder.context?.used, 458_002)
    }

    /// The side-model rule must not stick: after `/clear` and `/model haiku` every reading is small
    /// and on the new model; the second in a row is taken. One between two main readings is not.
    func testANewModelOnTwoReadingsInARowIsTaken() {
        func r(_ used: Int, _ model: String) -> ContextUsage { ContextUsage(used: used, size: 0, model: model) }
        var tracker = ClaudeTranscriptUsage.ContextTracker()
        tracker.read(r(458_000, "claude-opus-5-5"))
        tracker.read(r(1_200, "claude-haiku-5"))
        XCTAssertEqual(tracker.context?.used, 458_000, "one side-model reading is skipped")
        tracker.read(r(1_500, "claude-haiku-5"))
        XCTAssertEqual(tracker.context?.used, 1_500, "the second in a row on it: the conversation's model now")
        tracker.read(r(1_900, "claude-haiku-5"))
        XCTAssertEqual(tracker.context?.used, 1_900)

        var interleaved = ClaudeTranscriptUsage.ContextTracker()
        interleaved.read(r(458_000, "claude-opus-5-5"))
        interleaved.read(r(1_200, "claude-haiku-5"))
        interleaved.read(r(459_000, "claude-opus-5-5"))
        interleaved.read(r(1_300, "claude-haiku-5"))
        XCTAssertEqual(interleaved.context?.used, 459_000, "side calls between main readings never count")
    }

    /// The folder that reads the transcript on the tick keeps the last reading, bytes appended
    /// since the last read only.
    func testTheTranscriptFolderKeepsTheLastReading() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ctx-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let path = dir.appendingPathComponent("s.jsonl").path
        try (turn.joined(separator: "\n") + "\n").write(toFile: path, atomically: true, encoding: .utf8)
        var folder = TranscriptBackgroundFolder(transcriptPath: path)
        folder.read(path: path)
        // Haiku's 500 is over 10% of Opus's 1,203, so it is a reading of its own; the subagent's is skipped.
        XCTAssertEqual(folder.context?.used, 500, "the last main-thread message (Haiku), the subagent's skipped")
        XCTAssertEqual(folder.context?.model, "claude-haiku-5")
        let handle = try XCTUnwrap(FileHandle(forWritingAtPath: path))
        handle.seekToEndOfFile()
        handle.write(Data((assistant("msg_e", "claude-opus-5-5", input: 1, write: 10, read: 4_000, output: 5,
                                     text: "More", at: "2026-12-15T13:02:00.000Z") + "\n").utf8))
        try handle.close()
        folder.read(path: path)
        XCTAssertEqual(folder.context?.used, 4_011)
    }
}
