import Foundation

/// Handles a Claude Code `PostToolUse` payload. For a file-write tool, resolves the written
/// file's git repo + branch with local git and appends a `TouchedRepoEvent` to the session
/// log; for `Bash`, each repo the command wrote git state in (`ShellTouch`), and only a real
/// repo is logged. Cheap and local only — PostToolUse hooks block the agent, so no network here.
public enum PostToolUseHandler {
    public static let writeTools: Set<String> = ["Write", "Edit", "MultiEdit", "NotebookEdit"]
    public static let shellTool = "Bash"

    /// `runner` is where git runs — this Mac, or an ACP agent's environment, whose paths the
    /// payload then carries.
    public static func handle(payload: Data, base: URL, token: String,
                              now: () -> String = PostToolUseHandler.timestamp,
                              runner: CommandRunner = LocalCommandRunner()) {
        guard let obj = (try? JSONSerialization.jsonObject(with: payload)) as? [String: Any],
              let tool = obj["tool_name"] as? String else { return }
        let input = obj["tool_input"] as? [String: Any] ?? [:]
        let cwd = obj["cwd"] as? String ?? ""
        // (path recorded, directory git resolves at, whether a non-repo path is still logged)
        let targets: [(path: String, dir: String, keepOutsideRepo: Bool)]
        if writeTools.contains(tool) {
            guard let rawPath = (input["file_path"] as? String) ?? (input["notebook_path"] as? String),
                  !rawPath.isEmpty else { return }
            let absPath = rawPath.hasPrefix("/") ? rawPath : (cwd as NSString).appendingPathComponent(rawPath)
            targets = [(absPath, (absPath as NSString).deletingLastPathComponent, true)]
        } else if tool == shellTool, let command = input["command"] as? String {
            targets = ShellTouch.dirs(command: command, cwd: cwd).map { ($0, $0, false) }
        } else {
            return
        }
        guard !targets.isEmpty else { return }
        let sessionRoot = cwd.isEmpty ? nil : Git.repoRoot(at: cwd, runner: runner)
        for target in targets {
            let repoRoot = Git.repoRoot(at: target.dir, runner: runner)
            guard repoRoot != nil || target.keepOutsideRepo else { continue }
            let branch = repoRoot.flatMap { Git.branch(at: $0, runner: runner) }
            let event = TouchedRepoEvent(
                ts: now(), tool: tool, filePath: target.path,
                repoRoot: repoRoot, branch: branch,
                insideSessionRoot: repoRoot != nil && repoRoot == sessionRoot)
            HookLog.append(event, to: AdmiralPaths.touchedLog(base: base, token: token))
        }
    }

    public static func timestamp() -> String { ISO8601DateFormatter().string(from: Date()) }
}
