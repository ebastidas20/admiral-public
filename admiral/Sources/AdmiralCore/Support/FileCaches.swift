import Foundation

/// Files decoded once per change: a read stats the file and decodes it again only when its
/// `FileStamp` moved — for state the 1 s tick asks about every second, for every tab, that
/// almost never changes. Any writer (this process or a hook helper) changes the stamp, so
/// nothing has to tell the cache. A missing file is `nil`, and cached as such. Thread-safe.
final class StampedFileCache<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [String: (stamp: FileStamp, value: Value?)] = [:]
    private let decode: (Data) -> Value?

    init(decode: @escaping (Data) -> Value?) { self.decode = decode }

    func value(at url: URL) -> Value? {
        let stamp = FileStamp(path: url.path)
        if let entry = lock.withLock({ entries[url.path] }), entry.stamp == stamp { return entry.value }
        // Read after the stat: a write in between is cached under the older stamp, so the next
        // read sees a different stamp and decodes again — never the other way round.
        let value = stamp.exists ? (try? Data(contentsOf: url)).flatMap(decode) : nil
        lock.withLock { entries[url.path] = (stamp, value) }
        return value
    }

    /// Drop every entry whose path is not in `paths` (files gone from a listing).
    func retain(_ paths: Set<String>) {
        lock.withLock { entries = entries.filter { paths.contains($0.key) } }
    }
}

/// The complete lines appended to a JSONL file since the last read, by byte offset: a log the
/// tick folds every second is read from where it stopped, not from the start. A shrunk or
/// replaced file (another inode) starts over, and says so (`reset`), so the caller drops what
/// it folded. A line still being written (no newline yet) waits for the next read.
final class AppendedLines: @unchecked Sendable {
    private let lock = NSLock()
    private var offset: UInt64 = 0
    private var inode: UInt64?

    struct Read {
        /// The fold so far is void: the file shrank, was replaced, or is gone.
        var reset: Bool
        var lines: [Data]
    }

    func read(_ url: URL) -> Read {
        lock.withLock {
            let stamp = FileStamp(path: url.path)
            guard let size = stamp.size else {
                let reset = offset > 0 || inode != nil
                (offset, inode) = (0, nil)
                return Read(reset: reset, lines: [])
            }
            var reset = false
            if size < offset || (inode != nil && stamp.inode != inode) {
                reset = offset > 0
                offset = 0
            }
            inode = stamp.inode
            guard size > offset, let handle = try? FileHandle(forReadingFrom: url) else {
                return Read(reset: reset, lines: [])
            }
            defer { try? handle.close() }
            try? handle.seek(toOffset: offset)
            guard let data = try? handle.readToEnd(), let last = data.lastIndex(of: 0x0A) else {
                return Read(reset: reset, lines: [])
            }
            let complete = data[data.startIndex...last]
            offset += UInt64(complete.count)
            return Read(reset: reset, lines: complete.split(separator: 0x0A).map { Data($0) })
        }
    }
}

/// "At most every `interval`": the first ask is due, then one per interval. For tick work
/// that need not run every second (the idle sweeps).
public struct Cadence: Sendable {
    public let interval: TimeInterval
    private var last: Date?

    public init(every interval: TimeInterval) { self.interval = interval }

    /// Whether the work runs now; when it does, the next run is an interval away.
    public mutating func due(_ now: Date = Date()) -> Bool {
        if let last, now.timeIntervalSince(last) < interval { return false }
        last = now
        return true
    }
}
