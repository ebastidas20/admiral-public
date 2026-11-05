import XCTest
@testable import AdmiralCore

final class ShellTouchTests: XCTestCase {
    func testGitWriteRunsInTheCwd() {
        XCTAssertEqual(ShellTouch.dirs(command: "git commit -m x", cwd: "/w/repo"), ["/w/repo"])
    }

    func testCdBeforeTheGitWordMovesIt() {
        XCTAssertEqual(ShellTouch.dirs(command: "cd /w/a && git push origin HEAD", cwd: "/w"), ["/w/a"])
        XCTAssertEqual(ShellTouch.dirs(command: "cd sub; git add . && git commit -m 'a b'", cwd: "/w"), ["/w/sub"])
        XCTAssertEqual(ShellTouch.dirs(command: "pushd ../b >/dev/null && git rebase main", cwd: "/w/a"), ["/w/b"])
    }

    func testGitDashC() {
        XCTAssertEqual(ShellTouch.dirs(command: "git -C /w/r checkout -b feat/x", cwd: "/w"), ["/w/r"])
        XCTAssertEqual(ShellTouch.dirs(command: "cd /w && git -C r stash", cwd: "/"), ["/w/r"])
    }

    func testWorktreeAddAndGhPRCount() {
        XCTAssertEqual(ShellTouch.dirs(command: "git worktree add /w/wt -b x", cwd: "/w/r"), ["/w/r"])
        XCTAssertEqual(ShellTouch.dirs(command: "cd /w/wt && gh pr create --fill", cwd: "/"), ["/w/wt"])
        XCTAssertEqual(ShellTouch.dirs(command: "gh pr merge 12 --squash", cwd: "/w/r"), ["/w/r"])
    }

    func testReadOnlyCommandsDoNotCount() {
        for c in ["git status", "git log --oneline", "git diff", "gh pr view 3", "gh workflow run ci.yml",
                  "git worktree list", "echo git commit", "cat x | grep push"] {
            XCTAssertEqual(ShellTouch.dirs(command: c, cwd: "/w"), [], c)
        }
    }

    func testEnvAssignmentsAndSeveralRepos() {
        XCTAssertEqual(
            ShellTouch.dirs(command: "cd /w/a && GIT_EDITOR=true git merge x; cd /w/b && git push", cwd: "/"),
            ["/w/a", "/w/b"])
    }

    func testUnresolvableDirIsDropped() {
        XCTAssertEqual(ShellTouch.dirs(command: "cd ~/r && git commit -m x", cwd: "/w"), [])
        XCTAssertEqual(ShellTouch.dirs(command: "cd $R && git commit -m x", cwd: "/w"), [])
    }

    func testRedirectionsConsumeOnlyOperatorAndTarget() {
        XCTAssertEqual(ShellTouch.dirs(command: "git commit -m x >/dev/null 2>&1", cwd: "/w/r"), ["/w/r"])
        XCTAssertEqual(ShellTouch.dirs(command: "git -C /w/r push 2> err.log", cwd: "/"), ["/w/r"])
        XCTAssertEqual(ShellTouch.dirs(command: "git commit > out.log -m x", cwd: "/w/r"), ["/w/r"])
    }
}
