import XCTest
@testable import AdmiralCore

final class ChatTurnUsageTests: XCTestCase {
    private let tokens = TurnTokens(total: 115_232, input: 4, output: 535, cacheRead: 60_079, cacheWrite: 54_614,
                                    byModel: [.init(model: "claude-opus-5-5", total: 115_232, input: 4, output: 535,
                                                    cacheRead: 60_079, cacheWrite: 54_614)])

    @MainActor
    func testTheMirrorsUsageLineBecomesAUsageItemAfterTheReply() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("m.jsonl")
        let mirror = TranscriptMirror(url: url, sessionID: "s", cwd: "/tmp")
        mirror.userPrompt("hi")
        mirror.apply(.agentMessage("hello"))
        mirror.endTurn()
        mirror.turnUsage(tokens)
        let lines = try String(contentsOf: url, encoding: .utf8).split(separator: "\n")
        let events = ChatHistory.transcriptEvents(lines: lines, firstLine: 1, tools: true)
        let items = ChatFolder.fold(events).items
        guard case let .usage(_, got, _)? = items.last else { return XCTFail("\(items)") }
        XCTAssertEqual(got, tokens)
        XCTAssertTrue(items.contains { if case .reply = $0 { true } else { false } })
        XCTAssertFalse(items.last!.isActivity)
    }

    func testOffDropsTheUsageRowsOnlyThere() {
        let items: [ChatItem] = [.reply(id: 1, text: "a", ts: "t"), .usage(id: 2, tokens: tokens, ts: "t")]
        XCTAssertEqual(ChatRows.build(items, showActivity: true, turnTokens: .off).count, 1)
        XCTAssertEqual(ChatRows.build(items, showActivity: true, turnTokens: .collapsed).count, 2)
        XCTAssertEqual(ChatRows.build(items, showActivity: false, turnTokens: .expanded).count, 2)
    }
}
