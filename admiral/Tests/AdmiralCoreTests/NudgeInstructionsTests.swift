import XCTest
@testable import AdmiralCore

/// Nudges stay in a session's context until compaction, so they carry facts only, and how to
/// treat them is said once — the bridge MCP server's `instructions`, in the system prompt.
@MainActor
final class NudgeInstructionsTests: XCTestCase {
    /// The instructions have to reach claude, and `initialize` is the only reply that carries
    /// them. Lose this and the trimmed nudges arrive with no guidance at all.
    func testInitializeCarriesTheNudgeInstructions() throws {
        let (server, _) = try makeServer()
        XCTAssertEqual(try instructions(server),
                       NudgeInstructions.text + "\n\n" + AttentionInstructions.builtIn)
    }

    private func makeServer() throws -> (MCPServer, URL) {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("nudge-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: base) }
        let manager = SessionManager(host: FakeTerminalHost(),
                                     claudeHome: URL(fileURLWithPath: "/tmp/admiral-none"),
                                     executablePath: "/bin/echo", supportDir: base)
        return (MCPServer(bridge: BridgeCore(manager: manager, idGenerator: { "id" })), base)
    }

    private func instructions(_ server: MCPServer) throws -> String {
        let request = Data(#"{"jsonrpc":"2.0","id":1,"method":"initialize"}"#.utf8)
        let response = try XCTUnwrap(try JSONSerialization.jsonObject(
            with: server.handle(requestData: request, sessionToken: "A")) as? [String: Any])
        let result = try XCTUnwrap(response["result"] as? [String: Any])
        return try XCTUnwrap(result["instructions"] as? String)
    }

    func testBuiltInAttentionTextEndsWithTheDontMentionSentence() {
        XCTAssertTrue(AttentionInstructions.builtIn.hasSuffix(
            "Don't mention the notification in your reply; the user already got it."))
        XCTAssertTrue(AttentionInstructions.builtIn.hasPrefix("Whenever you need the user's input"))
    }

    func testAbsentOrBlankFileMeansTheBuiltIn() throws {
        let (_, base) = try makeServer()
        XCTAssertEqual(AttentionInstructions.text(base: base), AttentionInstructions.builtIn)
        XCTAssertFalse(AttentionInstructions.isCustomized(base: base))
        try "  \n ".write(to: AttentionInstructions.file(base: base), atomically: true, encoding: .utf8)
        XCTAssertEqual(AttentionInstructions.text(base: base), AttentionInstructions.builtIn)
        XCTAssertFalse(AttentionInstructions.isCustomized(base: base))
    }

    func testCustomTextIsReadAtInitializeTimeAndResetByDeletingTheFile() throws {
        let (server, base) = try makeServer()
        AttentionInstructions.set("Ping me only for prod.", base: base)
        XCTAssertTrue(AttentionInstructions.isCustomized(base: base))
        let custom = try instructions(server)
        XCTAssertEqual(custom, NudgeInstructions.text + "\n\nPing me only for prod.")
        XCTAssertFalse(custom.contains("Whenever you need the user's input"))
        AttentionInstructions.set(nil, base: base)
        XCTAssertFalse(FileManager.default.fileExists(atPath: AttentionInstructions.file(base: base).path))
        XCTAssertTrue(try instructions(server).contains(AttentionInstructions.builtIn))
    }

    func testSwitchOffDropsTheAttentionParagraphAndOnRestoresIt() throws {
        let (server, base) = try makeServer()
        XCTAssertTrue(AttentionInstructions.isEnabled(base: base), "on by default")
        AttentionInstructions.set("Custom text.", base: base)
        AttentionInstructions.setEnabled(false, base: base)
        XCTAssertFalse(AttentionInstructions.isEnabled(base: base))
        let off = try instructions(server)
        XCTAssertEqual(off, NudgeInstructions.text)
        XCTAssertFalse(off.contains("Custom text."))
        XCTAssertFalse(off.contains("call notify"))
        AttentionInstructions.setEnabled(true, base: base)
        XCTAssertTrue(try instructions(server).contains("Custom text."))
    }

    /// What each nudge used to repeat now lives in the instructions, once.
    func testInstructionsSayWhatTheNudgesNoLongerRepeat() {
        let text = NudgeInstructions.text
        for header in ["WATCHDOG CHECK", "GOALS CHECK", "PR WATCH"] {
            XCTAssertTrue(text.contains(header), header)
        }
        XCTAssertTrue(text.contains("continue it immediately after reporting"), text)
        XCTAssertTrue(text.contains("yours to land"), text)
        XCTAssertTrue(text.contains("restated to the user"), text)
    }

    func testPRWatchMessageIsFactsOnly() {
        let digest = PRDigest(number: 7, title: "fix it", url: "https://example.test/pr/7",
                              state: .blocked, checks: .running, approvals: 0)
        let text = PRWatchMessage.text(for: [PRChange(root: "/r/repo", digest: digest,
                                                      deltas: ["checks running"])])
        XCTAssertEqual(text, "PR WATCH — a pull request you are working on changed:\n"
                       + "repo #7 \"fix it\"\n  checks running\n  https://example.test/pr/7")
    }

    func testSeededWatchdogProbeDropsTheStandingInstruction() {
        XCTAssertEqual(WatchRule.seeded.probeTemplate,
                       "WATCHDOG CHECK — you were told: \"{trigger}\". Is that fully done "
                       + "(deployed AND validated in PROD)? Report via set_structured_output.")
    }

    func testGoalsProbeDropsTheStandingInstruction() throws {
        guard case let .success(goals) = SessionGoals.make(from: ["ship it"]) else {
            return XCTFail("fixture must be valid")
        }
        XCTAssertEqual(GoalsTemplate.probe(goals.outstanding),
                       "GOALS CHECK — these goals are still open: g1) ship it. Report which are "
                       + "now met via set_structured_output with `type` set to \"goals\" (one entry "
                       + "per goal id, with `done` true or false).")
    }
}
