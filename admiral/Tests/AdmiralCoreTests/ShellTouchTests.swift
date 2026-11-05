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

    // MARK: - scan: where the shell ends up

    func testScanEndDirFollowsCdAndPushd() {
        XCTAssertEqual(ShellTouch.scan(command: "cd /w/a", cwd: "/w").endDir, "/w/a")
        XCTAssertEqual(ShellTouch.scan(command: "cd sub && ls", cwd: "/w").endDir, "/w/sub")
        XCTAssertEqual(ShellTouch.scan(command: "pushd ../b >/dev/null", cwd: "/w/a").endDir, "/w/b")
        XCTAssertEqual(ShellTouch.scan(command: "cd ~ && cd /w/c", cwd: "/w").endDir, "/w/c")
    }

    func testScanEndDirWithoutCdIsTheCwd() {
        let r = ShellTouch.scan(command: "git commit -m x", cwd: "/w/r")
        XCTAssertEqual(r.dirs, ["/w/r"])
        XCTAssertEqual(r.endDir, "/w/r")
    }

    func testScanEndDirUnknownAfterHomePopdOrBareCd() {
        for c in ["cd ~", "cd ~/r", "cd $R", "cd", "pushd /w/a && popd"] {
            XCTAssertNil(ShellTouch.scan(command: c, cwd: "/w").endDir, c)
        }
    }

    func testEmptyCwdIsUnknownNeverEmptyPath() {
        XCTAssertEqual(ShellTouch.dirs(command: "git commit -m x", cwd: ""), [])
        XCTAssertNil(ShellTouch.scan(command: "ls", cwd: "").endDir)
        XCTAssertEqual(ShellTouch.dirs(command: "cd sub && git push", cwd: ""), [])
        let r = ShellTouch.scan(command: "cd /w/a && git push", cwd: "")
        XCTAssertEqual(r.dirs, ["/w/a"])
        XCTAssertEqual(r.endDir, "/w/a")
    }

    // MARK: - reads and value-taking git options

    func testStashAndTagReadsDoNotCount() {
        for c in ["git stash list", "git stash show -p", "git tag", "git tag -l", "git tag --list 'v*'"] {
            XCTAssertEqual(ShellTouch.dirs(command: c, cwd: "/w"), [], c)
        }
        for c in ["git stash", "git stash pop", "git tag v1", "git tag -d v1"] {
            XCTAssertEqual(ShellTouch.dirs(command: c, cwd: "/w"), ["/w"], c)
        }
    }

    func testGitOptionsConsumeTheirValue() {
        XCTAssertEqual(ShellTouch.dirs(command: "git -c commit.gpgsign=false commit -m x", cwd: "/w"), ["/w"])
        XCTAssertEqual(ShellTouch.dirs(command: "git --git-dir /w/.git --work-tree /w push", cwd: "/w"), ["/w"])
        XCTAssertEqual(ShellTouch.dirs(command: "git --namespace ns push", cwd: "/w"), ["/w"])
        XCTAssertEqual(ShellTouch.dirs(command: "git -c core.pager=cat log", cwd: "/w"), [])
        XCTAssertEqual(ShellTouch.dirs(command: "git --git-dir=/w/.git commit -m x", cwd: "/w"), ["/w"])
    }
}
