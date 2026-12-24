import Foundation

/// Reading only the end of a transcript, without losing each line's absolute number.
///
/// Events are `id`'d by `-(line number)`, and a row keeps its identity across reads, so a tail
/// read must number its lines exactly as a full read would. Reaching the file's start gives
/// that for free; otherwise it comes from a `LineCount` (kept per transcript by the caller and
/// advanced over appended bytes only), or, without one, from counting the head's newlines.
extension ChatHistory {
    /// How much a tail read pulls in at a time, walking backwards from the end.
    static let tailChunk = 256 * 1024

    /// A file's newline count up to `size`, for the file with inode `inode`.
    public struct LineCount: Equatable, Sendable {
        public var size: UInt64
        public var inode: UInt64
        public var newlines: Int

        /// The count for the file now: `previous` advanced over the appended bytes when the file
        /// only grew, or counted from scratch when it shrank or was replaced (another inode).
        /// Nil when the file can't be read.
        public static func counting(path: String, from previous: LineCount?) -> LineCount? {
            guard let handle = FileHandle(forReadingAtPath: path) else { return nil }
            defer { try? handle.close() }
            guard let (size, inode) = ChatHistory.sizeAndInode(handle) else { return nil }
            let kept = previous.flatMap { $0.inode == inode && $0.size <= size ? $0 : nil }
            var offset = kept?.size ?? 0
            var newlines = kept?.newlines ?? 0
            if offset < size {
                try? handle.seek(toOffset: offset)
                while offset < size {
                    let want = Int(min(UInt64(ChatHistory.tailChunk), size - offset))
                    guard let chunk = try? handle.read(upToCount: want), !chunk.isEmpty else { break }
                    newlines += ChatHistory.newlineCount(chunk)
                    offset += UInt64(chunk.count)
                }
            }
            return LineCount(size: offset, inode: inode, newlines: newlines)
        }
    }

    /// The file's last `count` lines and the 1-based number of the first of them. An unterminated
    /// last line counts as a line, as in a full read. With `lineCount` (for this same file), only
    /// the bytes it covered are read, and numbering comes from it. Nil when the file can't be read.
    public static func tailLines(path: String, count: Int,
                                 lineCount: LineCount? = nil) -> (lines: [Substring], firstLine: Int)? {
        guard let handle = FileHandle(forReadingAtPath: path) else { return nil }
        defer { try? handle.close() }
        guard let (fileSize, inode) = sizeAndInode(handle) else { return nil }
        let counted = lineCount.flatMap { $0.inode == inode && $0.size <= fileSize ? $0 : nil }
        let end = counted?.size ?? fileSize

        // Walk back until the bytes read hold `count` complete lines (each preceded by a newline).
        var chunks: [Data] = []
        var start = end
        var newlines = 0
        var trailing = false
        while start > 0 {
            let size = min(UInt64(tailChunk), start)
            start -= size
            try? handle.seek(toOffset: start)
            guard let chunk = try? handle.read(upToCount: Int(size)), chunk.count == Int(size) else { return nil }
            if chunks.isEmpty { trailing = chunk.last == 0x0A }
            newlines += newlineCount(chunk)
            chunks.append(chunk)
            if newlines - (trailing ? 1 : 0) >= max(count, 1) { break }
        }
        var bytes = Data(capacity: Int(end - start))
        for chunk in chunks.reversed() { bytes.append(chunk) }

        // Newlines before the first whole line read.
        var before = 0
        if start > 0, let cut = bytes.firstIndex(of: 0x0A) {
            bytes = bytes[(cut + 1)...]
            if let counted {
                before = counted.newlines - (newlines - 1)
            } else {
                before = headNewlines(handle, upTo: start) + 1
            }
        }
        var lines = String(decoding: bytes, as: UTF8.self).split(separator: "\n", omittingEmptySubsequences: false)
        if lines.last?.isEmpty == true { lines.removeLast() }
        let drop = max(0, lines.count - count)
        return (Array(lines[drop...]), before + 1 + drop)
    }

    // MARK: - Helpers

    static func sizeAndInode(_ handle: FileHandle) -> (UInt64, UInt64)? {
        var info = stat()
        guard fstat(handle.fileDescriptor, &info) == 0 else { return nil }
        return (UInt64(info.st_size), UInt64(info.st_ino))
    }

    /// Newlines in the file's first `limit` bytes.
    private static func headNewlines(_ handle: FileHandle, upTo limit: UInt64) -> Int {
        try? handle.seek(toOffset: 0)
        var offset: UInt64 = 0
        var newlines = 0
        while offset < limit {
            let want = Int(min(UInt64(tailChunk), limit - offset))
            guard let chunk = try? handle.read(upToCount: want), !chunk.isEmpty else { break }
            newlines += newlineCount(chunk)
            offset += UInt64(chunk.count)
        }
        return newlines
    }

    static func newlineCount(_ data: Data) -> Int {
        data.withUnsafeBytes { raw -> Int in
            guard var cursor = raw.baseAddress else { return 0 }
            var left = raw.count
            var found = 0
            while left > 0, let hit = memchr(cursor, 0x0A, left) {
                found += 1
                let consumed = cursor.distance(to: UnsafeRawPointer(hit)) + 1
                cursor += consumed
                left -= consumed
            }
            return found
        }
    }
}
