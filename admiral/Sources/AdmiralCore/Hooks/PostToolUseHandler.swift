import Foundation

/// Handles a Claude Code `PostToolUse` payload. For a file-write tool, resolves the written
/// file's git repo + branch with local git and appends a `TouchedRepoEvent` to the session
/// log; for `Bash`, each repo the command wrote git state in, and only a real repo is logged
/// (`TouchTargets` decides which). Cheap and local only — PostToolUse hooks block the agent,
/// so no network here.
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
        // The payload's cwd is where the call started (for Bash, the shell's directory then).
        let targets = TouchTargets.from(tool: tool, cwd: cwd) { input[$0] as? String }.targets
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
