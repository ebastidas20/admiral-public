import Darwin
import XCTest
@testable import AdmiralCore

/// ACP traffic logs stay bounded: rotated past a size, removed with their tab, pruned when
/// stale — and the mirror beside them (the transcript) is never touched.
final class AcpLogMaintenanceTests: XCTestCase {
    private var base: URL!

    override func setUp() {
        base = FileManager.default.temporaryDirectory.appendingPathComponent("acp-log-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(
            at: base.appendingPathComponent("acp"), withIntermediateDirectories: true)
    }
    override func tearDown() { try? FileManager.default.removeItem(at: base) }

    private func text(_ url: URL) -> String { (try? String(contentsOf: url, encoding: .utf8)) ?? "" }

    func testRotatesPastTheLimitKeepingOneOlderFile() {
        let log = AcpLog.url(base: base, session: "s")
        let older = AcpLog.rotatedURL(log)
        XCTAssertEqual(older.lastPathComponent, "s.log.1")
        for n in 0..<5 { AcpLog.append("line \(n) " + String(repeating: "x", count: 20), to: log, rotateAt: 100) }
        // 4 lines of 28 bytes pass 100: rotated once, the fifth starts the new log.
        XCTAssertEqual(text(older).split(separator: "\n").count, 4)
        XCTAssertTrue(text(log).hasPrefix("line 4"), text(log))
        for n in 5..<9 { AcpLog.append("line \(n) " + String(repeating: "x", count: 20), to: log, rotateAt: 100) }
        XCTAssertTrue(text(older).hasPrefix("line 4"), "the older file is replaced, not chained")
        XCTAssertFalse(FileManager.default.fileExists(atPath: log.path + ".2"))
        XCTAssertTrue(text(log).hasPrefix("line 8"), text(log))
    }

    /// The agent's stderr holds an `O_APPEND` descriptor across a rotation: it keeps writing
    /// into the live log (at its new end), not into the rotated copy.
    func testStderrDescriptorFollowsTheTruncatedLog() {
        let log = AcpLog.url(base: base, session: "s")
        let stderr = AcpLog.openAppending(log)
        defer { Darwin.close(stderr) }
        AcpLog.append(String(repeating: "y", count: 200), to: log, rotateAt: 100)
        XCTAssertEqual(AcpLog.size(log), 0)
        let line = Array("agent says hi\n".utf8)
        _ = line.withUnsafeBytes { Darwin.write(stderr, $0.baseAddress, $0.count) }
        XCTAssertEqual(text(log), "agent says hi\n")
        // A launch offset from before the rotation still finds the agent's line.
        XCTAssertEqual(AcpLog.lastAgentLine(log, after: 150), "agent says hi")
    }

    func testRemoveTakesTheLogAndItsOlderFileButNeverTheMirror() {
        let log = AcpLog.url(base: base, session: "s")
        let mirror = base.appendingPathComponent("acp/s.jsonl")
        try? Data("{}\n".utf8).write(to: mirror)
        AcpLog.append(String(repeating: "z", count: 200), to: log, rotateAt: 100)
        AcpLog.append("after", to: log)
        AcpLog.remove(base: base, session: "s")
        XCTAssertFalse(FileManager.default.fileExists(atPath: log.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: AcpLog.rotatedURL(log).path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: mirror.path))
        // The closing agent's last lines do not bring it back…
        AcpLog.append("acp: agent exit status 0", to: log)
        XCTAssertFalse(FileManager.default.fileExists(atPath: log.path))
        // …until a launch opens it again.
        Darwin.close(AcpLog.openAppending(log))
        AcpLog.append("relaunched", to: log)
        XCTAssertEqual(text(log), "relaunched\n")
    }

    func testPruneDropsStaleClosedLogsOnly() throws {
        let dir = base.appendingPathComponent("acp")
        let now = Date()
        let old = now.addingTimeInterval(-AcpLog.pruneAfter - 60)
        func make(_ name: String, at date: Date) throws {
            let url = dir.appendingPathComponent(name)
            try Data("x\n".utf8).write(to: url)
            try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: url.path)
        }
        try make("gone.log", at: old)
        try make("gone.log.1", at: old)
        try make("gone.jsonl", at: old)
        try make("open.log", at: old)
        try make("recent.log", at: now)
        AcpLog.prune(base: base, open: ["open"], now: now)
        let left = try FileManager.default.contentsOfDirectory(atPath: dir.path).sorted()
        XCTAssertEqual(left, ["gone.jsonl", "open.log", "recent.log"])
    }

    func testTracedLinesStayMasked() {
        let line = #"{"headers":[{"name":"Authorization","value":"Bearer secret-token"}]}"#
        XCTAssertFalse(JSONRPCConnection.traced("->", line).contains("secret-token"))
    }
}
