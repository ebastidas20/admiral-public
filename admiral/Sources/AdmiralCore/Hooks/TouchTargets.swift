import Foundation

/// What one tool call touches — the single decision both the live `PostToolUseHandler` and a
/// transcript seed (`TranscriptFootprint`) make. A file-write tool touches its file (logged even
/// outside a repo); `Bash` touches each directory it wrote git state in (`ShellTouch`, real repos
/// only). Any other tool touches nothing.
public enum TouchTargets {
    public struct Target: Equatable {
        /// What the log records as the touched path.
        public let path: String
        /// Where git resolves the repo.
        public let dir: String
        /// Whether a path outside any repo is still logged.
        public let keepOutsideRepo: Bool
    }

    /// `string` reads one string field of the tool's input (callers hold it in different shapes).
    /// `cwd` is where the call started; `endDir` is where a shell is left for the next call
    /// (`cwd` for a non-shell tool, nil when unknown — see `ShellTouch.scan`).
    public static func from(tool: String, cwd: String,
                            string: (String) -> String?) -> (targets: [Target], endDir: String?) {
        let start = cwd.isEmpty ? nil : cwd
        if PostToolUseHandler.writeTools.contains(tool) {
            guard let rawPath = string("file_path") ?? string("notebook_path"), !rawPath.isEmpty else {
                return ([], start)
            }
            let absPath = rawPath.hasPrefix("/") ? rawPath : (cwd as NSString).appendingPathComponent(rawPath)
            return ([Target(path: absPath, dir: (absPath as NSString).deletingLastPathComponent,
                            keepOutsideRepo: true)], start)
        }
        guard tool == PostToolUseHandler.shellTool, let command = string("command") else { return ([], start) }
        let scan = ShellTouch.scan(command: command, cwd: cwd)
        return (scan.dirs.map { Target(path: $0, dir: $0, keepOutsideRepo: false) }, scan.endDir)
    }
}
