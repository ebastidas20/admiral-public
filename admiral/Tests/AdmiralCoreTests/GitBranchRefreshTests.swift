import XCTest
@testable import AdmiralCore

/// The branch chip's reads: one batched runner call, a slow poll, and — for a repo on this
/// Mac — a checkout seen by stat'ing its `HEAD`, so the chip still follows within a tick.
@MainActor
final class GitBranchRefreshTests: XCTestCase {
    private var dir: URL!

    override func setUp() {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("git-branch-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }
    override func tearDown() { try? FileManager.default.removeItem(at: dir) }

    @discardableResult
    private func git(_ args: String..., at path: URL) -> String {
        LocalCommandRunner().run(["git", "-C", path.path] + args, cwd: nil, timeout: 10)?.stdout ?? ""
    }

    private func repo(_ name: String) -> URL {
        let url = dir.appendingPathComponent(name)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        git("init", "-q", "-b", "main", at: url)
        git("-c", "user.email=t@t", "-c", "user.name=t", "commit", "-q", "--allow-empty", "-m", "x", at: url)
        return url
    }

    private func until(_ what: String, _ condition: () -> Bool) async {
        let deadline = Date().addingTimeInterval(5)
        while !condition() {
            if Date() > deadline { return XCTFail("timed out waiting for \(what)") }
            try? await Task.sleep(nanoseconds: 2_000_000)
        }
    }

    func testHeadsReadsEveryFolderInOneCall() {
        let a = repo("a"), b = repo("b")
        git("checkout", "-q", "-b", "feature", at: b)
        git("checkout", "-q", "--detach", at: a)
        let plain = dir.appendingPathComponent("plain")
        try? FileManager.default.createDirectory(at: plain, withIntermediateDirectories: true)
        let heads = Git.heads(at: [a.path, b.path, plain.path])
        XCTAssertEqual(heads?.map(\.branch), [nil, "feature", nil], "detached, a branch, not a repo")
        XCTAssertEqual(heads?[1].headFile.map { URL(fileURLWithPath: $0).resolvingSymlinksInPath().path },
                       b.appendingPathComponent(".git/HEAD").resolvingSymlinksInPath().path)
        XCTAssertNil(heads?[2].gitDir)
        XCTAssertEqual(Git.heads(at: []), [])
    }

    func testParseHeadsNeedsOneRecordPerFolder() {
        XCTAssertEqual(Git.parseHeads("main\u{1F}/r/.git\u{1E}\u{1F}\u{1E}", count: 2),
                       [Git.Head(branch: "main", gitDir: "/r/.git"), Git.Head(branch: nil, gitDir: nil)])
        XCTAssertNil(Git.parseHeads("main\u{1F}/r/.git\u{1E}", count: 2), "a short answer is no answer")
        XCTAssertNil(Git.parseHeads("", count: 1))
    }

    func testRootAndBranchInOneCall() {
        let a = repo("a")
        let sub = a.appendingPathComponent("src")
        try? FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
        let found = Git.rootAndBranch(at: sub.path)
        XCTAssertEqual(found.map { URL(fileURLWithPath: $0.root).resolvingSymlinksInPath().path },
                       a.resolvingSymlinksInPath().path)
        XCTAssertEqual(found?.branch, "main")
        git("checkout", "-q", "--detach", at: a)
        XCTAssertNotNil(Git.rootAndBranch(at: a.path))
        XCTAssertNil(Git.rootAndBranch(at: a.path)?.branch, "detached")
        XCTAssertNil(Git.rootAndBranch(at: dir.path), "not a repo")
        // No commit yet: HEAD does not resolve, so the two-read fallback answers.
        let fresh = dir.appendingPathComponent("fresh")
        try? FileManager.default.createDirectory(at: fresh, withIntermediateDirectories: true)
        git("init", "-q", "-b", "trunk", at: fresh)
        XCTAssertEqual(Git.rootAndBranch(at: fresh.path)?.branch, "trunk")
    }

    func testMentionsGit() {
        for yes in ["git checkout x", "cd a && git switch -c b", "gh pr checkout 12", "git", "(git pull)"] {
            XCTAssertTrue(Git.mentionsGit(yes), yes)
        }
        for no in ["swift test", "legit run", "cat .git/HEAD", "digit 3", "ls ./git-tools"] {
            XCTAssertFalse(Git.mentionsGit(no), no)
        }
    }

    func testRootCacheKeepsHitsAndRetriesMissesAfterTheirTTL() {
        var clock = Date()
        let cache = GitRootCache(now: { clock })
        var asks = 0
        XCTAssertEqual(cache.root(at: "/a") { _ in asks += 1; return "/a" }, "/a")
        XCTAssertEqual(cache.root(at: "/a") { _ in asks += 1; return "/x" }, "/a")
        XCTAssertNil(cache.root(at: "/b") { _ in asks += 1; return nil })
        XCTAssertNil(cache.root(at: "/b") { _ in asks += 1; return "/b" }, "a miss is kept for a while")
        clock = clock.addingTimeInterval(GitRootCache.missTTL + 1)
        XCTAssertEqual(cache.root(at: "/b") { _ in asks += 1; return "/b" }, "/b", "then asked again (a git init)")
        XCTAssertEqual(asks, 3)
    }

    /// A PTY tab: after the first read, nothing runs git until the poll comes round — unless
    /// the repo's HEAD file changed, which a `git checkout` does; then the very next tick reads.
    func testLocalCheckoutIsSeenOnTheNextTickWithoutPolling() async throws {
        let cwd = repo("work")
        let manager = SessionManager(host: FakeTerminalHost(), claudeHome: dir.appendingPathComponent("home"),
                                     executablePath: "/usr/bin/claude")
        let tab = manager.commission(callsign: "x", cwd: cwd.path)
        func branch() -> String? { manager.sessions.first { $0.id == tab.id }?.gitBranch }
        let t0 = Date()
        manager.refreshGitBranch(for: tab.id, now: t0)
        await until("first read") { !manager.isRefreshingBranch(tab.id) && branch() == "main" }

        manager.refreshGitBranch(for: tab.id, now: t0.addingTimeInterval(1))
        XCTAssertFalse(manager.isRefreshingBranch(tab.id), "nothing moved: no git")

        git("checkout", "-q", "-b", "feature", at: cwd)
        manager.refreshGitBranch(for: tab.id, now: t0.addingTimeInterval(2))
        XCTAssertTrue(manager.isRefreshingBranch(tab.id), "HEAD moved: read now, not in 30 s")
        await until("checkout") { branch() == "feature" }

        await until("settled") { !manager.isRefreshingBranch(tab.id) }
        manager.refreshGitBranch(for: tab.id, now: t0.addingTimeInterval(3))
        XCTAssertFalse(manager.isRefreshingBranch(tab.id))
        manager.refreshGitBranch(for: tab.id, now: t0.addingTimeInterval(2 + SessionManager.branchPollInterval))
        XCTAssertTrue(manager.isRefreshingBranch(tab.id), "the poll still comes round")
        await until("settled") { !manager.isRefreshingBranch(tab.id) }
        manager.terminateAll()
    }
}
