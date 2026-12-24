import Foundation

/// Tiny read-only git helper for the status bar / list subtitle and the touched-repos log.
/// `runner` decides where git runs: this Mac by default, or an ACP agent's environment.
enum Git {
    static func branch(at cwd: String, runner: CommandRunner = LocalCommandRunner()) -> String? {
        output(["git", "-C", cwd, "symbolic-ref", "--short", "HEAD"], runner: runner)
    }

    static func repoRoot(at cwd: String, runner: CommandRunner = LocalCommandRunner()) -> String? {
        output(["git", "-C", cwd, "rev-parse", "--show-toplevel"], runner: runner)
    }

    /// One folder's answer in a `heads` read: its branch (nil when detached, or not a repo) and
    /// its git dir (nil when not a repo), whose `HEAD` file moves on every checkout.
    struct Head: Equatable, Sendable {
        var branch: String?
        var gitDir: String?
        /// The file a checkout rewrites — what a local tab stats instead of asking git.
        var headFile: String? { gitDir.map { ($0 as NSString).appendingPathComponent("HEAD") } }
    }

    /// Branch and git dir of every folder in ONE runner call — for an ACP tab that is one
    /// `docker exec`, not one per folder. A `sh` loop prints both per folder, fields split by
    /// US (0x1F) and folders by RS (0x1E), which no path or branch name carries. Nil when the
    /// run fails or its answer doesn't have one record per folder; `[]` for no folders.
    static func heads(at folders: [String], runner: CommandRunner = LocalCommandRunner()) -> [Head]? {
        guard !folders.isEmpty else { return [] }
        let script = #"for d; do printf '%s\037%s\036' "$(git -C "$d" symbolic-ref --short -q HEAD 2>/dev/null)" "#
            + #""$(git -C "$d" rev-parse --absolute-git-dir 2>/dev/null)"; done"#
        guard let result = runner.run(["sh", "-c", script, "sh"] + folders, cwd: nil, timeout: runner.defaultTimeout),
              result.code == 0 else { return nil }
        return parseHeads(result.stdout, count: folders.count)
    }

    /// The `heads` script's answer, one `Head` per record; nil unless exactly `count` came back.
    static func parseHeads(_ stdout: String, count: Int) -> [Head]? {
        var records = stdout.components(separatedBy: "\u{1E}")
        if records.last?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == true { records.removeLast() }
        guard records.count == count else { return nil }
        return records.map { record in
            let fields = record.components(separatedBy: "\u{1F}")
            func field(_ i: Int) -> String? {
                guard i < fields.count else { return nil }
                let text = fields[i].trimmingCharacters(in: .whitespacesAndNewlines)
                return text.isEmpty ? nil : text
            }
            return Head(branch: field(0), gitDir: field(1))
        }
    }

    /// The repo root and branch of `cwd` in one git call (`rev-parse --show-toplevel
    /// --symbolic-full-name HEAD`): nil when it is not a repo. A detached HEAD has no branch.
    /// A repo with no commit yet fails `HEAD`, so that case falls back to the two reads.
    static func rootAndBranch(at cwd: String, runner: CommandRunner = LocalCommandRunner())
        -> (root: String, branch: String?)? {
        let argv = ["git", "-C", cwd, "rev-parse", "--show-toplevel", "--symbolic-full-name", "HEAD"]
        if let result = runner.run(argv, cwd: nil, timeout: runner.defaultTimeout), result.code == 0 {
            let lines = result.stdout.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
            if let root = lines.first, !root.isEmpty {
                let ref = lines.dropFirst().first ?? ""
                let prefix = "refs/heads/"
                return (root, ref.hasPrefix(prefix) ? String(ref.dropFirst(prefix.count)) : nil)
            }
        }
        guard let root = repoRoot(at: cwd, runner: runner) else { return nil }
        return (root, branch(at: root, runner: runner))
    }

    /// Whether a shell command runs git or gh — a checkout, a `gh pr checkout`, anything that
    /// may move a branch. Loose on purpose: a false yes costs one branch read.
    static func mentionsGit(_ command: String) -> Bool {
        command.range(of: #"(^|[^\w./-])(git|gh)(\s|$)"#, options: .regularExpression) != nil
    }

    /// Trimmed stdout of a successful run; nil on failure, timeout (the runner's own bound —
    /// unbounded locally, as always) or empty output.
    private static func output(_ argv: [String], runner: CommandRunner) -> String? {
        guard let result = runner.run(argv, cwd: nil, timeout: runner.defaultTimeout),
              result.code == 0 else { return nil }
        let text = result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : text
    }
}

/// Where a tab reads git (`SessionManager.gitAccess`).
struct GitAccess {
    let runner: CommandRunner
    /// The runner is this Mac, so the repos' `HEAD` files can be stat'ed instead of asking git.
    let watchesHead: Bool
}

/// Repo roots by folder, for one runner (one tab's environment): a folder's root only changes
/// on a `git init` or a repo moved, so asking git again for every write is waste — each ask
/// may be a `docker exec`. A miss is kept briefly (`missTTL`), so a `git init` is found.
public final class GitRootCache: @unchecked Sendable {
    static let missTTL: TimeInterval = 60
    private let lock = NSLock()
    private var roots: [String: (root: String?, at: Date)] = [:]
    private let now: @Sendable () -> Date

    public init(now: @escaping @Sendable () -> Date = Date.init) { self.now = now }

    /// The cached root of `folder`, or what `resolve` says (then cached).
    func root(at folder: String, resolve: (String) -> String?) -> String? {
        let cached = lock.withLock { roots[folder] }
        if let cached, cached.root != nil || now().timeIntervalSince(cached.at) < Self.missTTL {
            return cached.root
        }
        let root = resolve(folder)
        lock.withLock { roots[folder] = (root, now()) }
        return root
    }

    /// Learn a root found another way (`Git.rootAndBranch`), so the next ask is free.
    func remember(_ root: String, for folder: String) {
        lock.withLock { roots[folder] = (root, now()) }
    }
}
