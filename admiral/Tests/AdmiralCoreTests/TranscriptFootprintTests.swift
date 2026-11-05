import XCTest
@testable import AdmiralCore

final class TranscriptFootprintTests: XCTestCase {
    private func git(_ args: [String], cwd: String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        p.arguments = ["git"] + args
        p.currentDirectoryURL = URL(fileURLWithPath: cwd)
        p.environment = [
            "GIT_CONFIG_GLOBAL": "/dev/null", "GIT_CONFIG_SYSTEM": "/dev/null",
            "PATH": ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin:/bin", "HOME": cwd,
        ]
        p.standardOutput = Pipe(); p.standardError = Pipe()
        try? p.run(); p.waitUntilExit()
    }
    private func tmp(_ name: String) -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("\(name)-\(UUID().uuidString)")
    }

    /// One assistant transcript line carrying a single `tool_use` block (and, optionally, the
    /// line's own top-level `cwd`, as claude writes it).
    private func toolLine(_ id: String, _ name: String, _ input: [String: String], cwd: String? = nil) -> String {
        let block: [String: Any] = ["type": "tool_use", "id": id, "name": name, "input": input]
        var line: [String: Any] = ["type": "assistant",
                                   "message": ["role": "assistant", "content": [block]]]
        if let cwd { line["cwd"] = cwd }
        let data = try! JSONSerialization.data(withJSONObject: line)
        return String(decoding: data, as: UTF8.self)
    }

    private func writeTranscript(_ lines: [String]) throws -> URL {
        let tx = tmp("tx").appendingPathExtension("jsonl")
        try lines.joined(separator: "\n").write(to: tx, atomically: true, encoding: .utf8)
        addTeardownBlock { try? FileManager.default.removeItem(at: tx) }
        return tx
    }

    private func gitRepo() throws -> URL {
        let repo = tmp("repo")
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: repo) }
        git(["init", "-q"], cwd: repo.path)
        return repo
    }

    private func canonical(_ path: String) -> String { URL(fileURLWithPath: path).resolvingSymlinksInPath().path }

    func testSeedsReposFromWriteToolCalls() throws {
        let fm = FileManager.default
        let repo = tmp("repo")
        try fm.createDirectory(at: repo.appendingPathComponent("sub"), withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: repo) }
        git(["init", "-q"], cwd: repo.path)
        git(["checkout", "-q", "-b", "feature/z"], cwd: repo.path)

        let tx = tmp("tx").appendingPathExtension("jsonl")
        try fm.createDirectory(at: tx.deletingLastPathComponent(), withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tx.deletingLastPathComponent()) }
        let lines = [
            toolLine("1", "Edit", ["file_path": "\(repo.path)/sub/a.swift"]),
            toolLine("2", "Write", ["file_path": "\(repo.path)/b.swift"]),
            toolLine("3", "NotebookEdit", ["notebook_path": "\(repo.path)/n.ipynb"]),
            // A non-write tool — must be ignored.
            toolLine("4", "Bash", ["command": "ls"]),
            // A user line — must be ignored.
            #"{"type":"user","message":{"role":"user","content":"hi"}}"#,
        ]
        try lines.joined(separator: "\n").write(to: tx, atomically: true, encoding: .utf8)

        let repos = TranscriptFootprint.repos(transcriptPath: tx.path, cwd: repo.path)
        XCTAssertEqual(repos.count, 1)
        XCTAssertEqual(URL(fileURLWithPath: repos[0].root).resolvingSymlinksInPath().path,
                       repo.resolvingSymlinksInPath().path)
        XCTAssertEqual(repos[0].branches, ["feature/z"])
        XCTAssertTrue(repos[0].insideSessionRoot)
        XCTAssertEqual(repos[0].filesWritten, 3, "Edit + Write + NotebookEdit; Bash ignored")
    }

    func testSeedsRepoFromBashGitWrite() throws {
        let fm = FileManager.default
        let repo = tmp("repo")
        try fm.createDirectory(at: repo, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: repo) }
        git(["init", "-q"], cwd: repo.path)
        let tx = tmp("tx").appendingPathExtension("jsonl")
        try fm.createDirectory(at: tx.deletingLastPathComponent(), withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tx.deletingLastPathComponent()) }
        let lines = [
            toolLine("1", "Bash", ["command": "cd \(repo.path) && git commit -m x"]),
            toolLine("2", "Bash", ["command": "git status"]),
        ]
        try lines.joined(separator: "\n").write(to: tx, atomically: true, encoding: .utf8)
        let repos = TranscriptFootprint.repos(transcriptPath: tx.path, cwd: "/")
        XCTAssertEqual(repos.count, 1)
        XCTAssertEqual(URL(fileURLWithPath: repos[0].root).resolvingSymlinksInPath().path,
                       repo.resolvingSymlinksInPath().path)
    }

    /// The shell keeps its `cd` from one Bash call to the next.
    func testBashCarriesTheShellDirectoryAcrossLines() throws {
        let repo = try gitRepo()
        let tx = try writeTranscript([
            toolLine("1", "Bash", ["command": "cd \(repo.path)"]),
            toolLine("2", "Bash", ["command": "git commit -m x"]),
        ])
        let repos = TranscriptFootprint.repos(transcriptPath: tx.path, cwd: "/")
        XCTAssertEqual(repos.map { canonical($0.root) }, [canonical(repo.path)])
    }

    /// A line's own `cwd` (claude records where it was) is where that line's command starts.
    func testALinesOwnCwdWins() throws {
        let repo = try gitRepo()
        let tx = try writeTranscript([
            toolLine("1", "Bash", ["command": "cd /"]),
            toolLine("2", "Bash", ["command": "git commit -m x"], cwd: repo.path),
        ])
        let repos = TranscriptFootprint.repos(transcriptPath: tx.path, cwd: "/")
        XCTAssertEqual(repos.map { canonical($0.root) }, [canonical(repo.path)])
    }

    func testMissingTranscriptReturnsEmpty() {
        XCTAssertEqual(
            TranscriptFootprint.repos(transcriptPath: "/nope/\(UUID().uuidString).jsonl", cwd: "/tmp"), [])
    }
}
