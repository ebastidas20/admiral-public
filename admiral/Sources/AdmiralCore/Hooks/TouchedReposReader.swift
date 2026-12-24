import Foundation

/// Aggregates a session's `touched.jsonl` into the distinct git repos it has written to, in
/// first-touched order. Events with no repo root (non-git writes) are ignored. `read` folds
/// the whole log; the tick uses a `TouchedReposFold`, which reads only what was appended.
public enum TouchedReposReader {
    public static func read(base: URL, token: String) -> [TouchedRepo] {
        read(logURL: AdmiralPaths.touchedLog(base: base, token: token))
    }

    public static func read(logURL: URL) -> [TouchedRepo] {
        guard let content = try? String(contentsOf: logURL, encoding: .utf8) else { return [] }
        var repos = TouchedReposAggregate()
        for sub in content.split(separator: "\n", omittingEmptySubsequences: true) {
            repos.add(line: Data(sub.utf8))
        }
        return repos.repos
    }
}

/// The fold both readers share: one event at a time into distinct repos.
struct TouchedReposAggregate {
    private var byRoot: [String: TouchedRepo] = [:]
    private var order: [String] = []
    private let decoder = JSONDecoder()

    var repos: [TouchedRepo] { order.compactMap { byRoot[$0] } }

    mutating func add(line: Data) {
        guard let e = try? decoder.decode(TouchedRepoEvent.self, from: line),
              let root = e.repoRoot else { return }
        if var repo = byRoot[root] {
            repo.filesWritten += 1
            if let b = e.branch, !repo.branches.contains(b) { repo.branches.append(b) }
            byRoot[root] = repo
        } else {
            byRoot[root] = TouchedRepo(
                root: root, branches: [e.branch].compactMap { $0 },
                filesWritten: 1, insideSessionRoot: e.insideSessionRoot)
            order.append(root)
        }
    }
}

/// One session's `touched.jsonl`, folded as it grows: each read decodes only the lines
/// appended since the last (`AppendedLines`), and starts over when the log shrank or was
/// replaced. Thread-safe, so the tick can hand it to a detached read.
public final class TouchedReposFold: @unchecked Sendable {
    private let lines = AppendedLines()
    private let lock = NSLock()
    private var aggregate = TouchedReposAggregate()
    private var readOnce = false

    public init() {}

    /// The repos so far; nil when nothing changed since the last read (the caller has them).
    public func read(_ logURL: URL) -> [TouchedRepo]? {
        lock.withLock {
            let read = lines.read(logURL)
            if read.reset { aggregate = TouchedReposAggregate() }
            guard read.reset || !read.lines.isEmpty || !readOnce else { return nil }
            readOnce = true
            for line in read.lines { aggregate.add(line: line) }
            return aggregate.repos
        }
    }
}
