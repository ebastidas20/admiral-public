import Foundation

/// Which directories a shell command changed git state in — the one rule both a live Bash /
/// `execute` call (`PostToolUseHandler`) and a transcript seed (`TranscriptFootprint`) use.
///
/// A command counts when one of its simple commands writes git state (`git commit|push|…`,
/// `git worktree add`, `gh pr create|merge`). Where it ran is tracked through `cd`/`pushd`
/// and `git -C`, starting from `cwd`; a directory that needs the shell to resolve (`~`, `$X`)
/// makes that command's directory unknown, and it is dropped. Read-only git is never a touch.
public enum ShellTouch {
    static let gitWrites: Set<String> = [
        "commit", "push", "merge", "rebase", "cherry-pick", "revert", "am", "apply", "reset",
        "checkout", "switch", "stash", "tag",
    ]

    /// The touched directories, and the directory the shell ends in — what the NEXT command in
    /// the same shell starts from (an agent's shell keeps its `cd` between tool calls). `endDir`
    /// is nil when it went somewhere this rule cannot resolve (`cd ~`, `cd $X`, a bare `cd`,
    /// `popd`); the caller then falls back to its own folder. An empty `cwd` is unknown, not `""`.
    public static func scan(command: String, cwd: String) -> (dirs: [String], endDir: String?) {
        var out: [String] = []
        var dir: String? = cwd.isEmpty ? nil : cwd
        for words in simpleCommands(command) {
            var w = words.drop { $0.contains("=") && !$0.hasPrefix("-") && !$0.hasPrefix("=") }
            guard let head = w.first else { continue }
            w = w.dropFirst()
            switch head {
            case "cd", "pushd":
                dir = w.first { !$0.hasPrefix("-") }.flatMap { resolve($0, from: dir) }
            case "popd":
                dir = nil
            case "git":
                var at = dir
                while let flag = w.first, flag.hasPrefix("-") {
                    w = w.dropFirst()
                    if flag == "-C", let path = w.first { at = resolve(path, from: at); w = w.dropFirst() }
                    else if gitValueOptions.contains(flag) { w = w.dropFirst() }
                }
                guard let verb = w.first else { continue }
                if writes(verb: verb, args: w.dropFirst()), let at, !out.contains(at) { out.append(at) }
            case "gh":
                guard w.first == "pr", let verb = w.dropFirst().first, ["create", "merge"].contains(verb),
                      let at = dir, !out.contains(at) else { continue }
                out.append(at)
            default:
                continue
            }
        }
        return (out, dir)
    }

    public static func dirs(command: String, cwd: String) -> [String] { scan(command: command, cwd: cwd).dirs }

    /// git's global options whose value is the next word (`-C` is handled apart: it moves the dir).
    static let gitValueOptions: Set<String> = ["-c", "--git-dir", "--work-tree", "--namespace"]

    /// A write verb, minus its read-only forms: `stash list|show`, and `tag` alone or `-l`/`--list`.
    private static func writes(verb: String, args: ArraySlice<String>) -> Bool {
        switch verb {
        case "worktree": return args.first == "add"
        case "stash": return !["list", "show"].contains(args.first ?? "")
        case "tag": return args.first.map { !["-l", "--list"].contains($0) } ?? false
        default: return gitWrites.contains(verb)
        }
    }

    /// `&&`, `||`, `;`, `|` and newlines split simple commands; quotes group words (no escapes,
    /// no substitution — a command that needs those is not one this rule can read anyway).
    /// A redirection (`>f`, `> f`, `>>f`, `2>&1`, `<f`) is consumed whole — its operator, an
    /// fd number before it, and its one target — and never becomes a word.
    static func simpleCommands(_ command: String) -> [[String]] {
        var commands: [[String]] = [[]]
        var word = ""
        var quote: Character?
        func endWord() { if !word.isEmpty { commands[commands.count - 1].append(word); word = "" } }
        func endCommand() { endWord(); if !(commands.last ?? []).isEmpty { commands.append([]) } }
        func isBreak(_ c: Character) -> Bool { c == " " || c == "\t" || c == ";" || c == "|" || c == "&" || c == "\n" }
        var chars = Array(command)[...]
        while let c = chars.popFirst() {
            if let q = quote {
                if c == q { quote = nil } else { word.append(c) }
            } else if c == "'" || c == "\"" {
                quote = c
            } else if c == ";" || c == "\n" || c == "|" || (c == "&" && chars.first == "&") {
                if c == "&" || (c == "|" && chars.first == "|") { chars = chars.dropFirst() }
                endCommand()
            } else if c == " " || c == "\t" {
                endWord()
            } else if c == ">" || c == "<" {
                // An fd number right before the operator (`2>`) belongs to it.
                if !word.isEmpty, word.allSatisfy(\.isNumber) { word = "" }
                endWord()
                while chars.first == ">" || chars.first == "<" { chars = chars.dropFirst() }
                if chars.first == "&" { chars = chars.dropFirst() }
                while chars.first == " " || chars.first == "\t" { chars = chars.dropFirst() }
                while let n = chars.first, !isBreak(n) { chars = chars.dropFirst() }
            } else {
                word.append(c)
            }
        }
        endWord()
        return commands.filter { !$0.isEmpty }
    }

    private static func resolve(_ path: String, from base: String?) -> String? {
        guard !path.hasPrefix("~"), !path.hasPrefix("$") else { return nil }
        let joined = path.hasPrefix("/") ? path : base.map { ($0 as NSString).appendingPathComponent(path) }
        return joined.map { ($0 as NSString).standardizingPath }
    }
}
