import Foundation

/// One row of the Chat list as the AppKit table draws it (`ChatList` in the App): every thing the
/// chat column shows, flat, in order — the "Beginning of conversation" header, the empty state,
/// each day divider, each timeline row (`ChatRow`), each item of an opened run of activity, the
/// Working row, and the bottom margin. The space above a row (`gap`) is part of the row, so the
/// table needs no spacing of its own and a tool call can sit tight under the one above it.
public struct ChatListRow: Identifiable, Equatable, Sendable {
    /// Stable across rebuilds: a row keeps its id while it is shown, so a change is an insert, a
    /// removal or a reload of that row — never a reload of the list.
    public enum ID: Hashable, Sendable {
        case header, empty, working, end
        /// The day divider above timeline row `n`.
        case day(Int)
        /// Timeline row `n` (`ChatRow.id`): an item, or a folded run of activity.
        case row(Int)
        /// Item `n` of an opened run (the run itself is `.row` of its first item's id).
        case runItem(Int)
    }

    public enum Content: Equatable, Sendable {
        case header
        case empty
        case day(ts: String)
        case item(ChatItem)
        case run(id: Int, items: [ChatItem], open: Bool)
        case working(since: String?, liveOutput: String?)
        /// The column's bottom padding: nothing drawn, `gap` tall.
        case end
    }

    public let id: ID
    public let content: Content
    /// The space above it, inside the row.
    public let gap: Double

    public init(id: ID, content: Content, gap: Double) {
        self.id = id
        self.content = content
        self.gap = gap
    }

    /// A row whose height is known without drawing it (the bottom padding).
    public var fixedHeight: Double? {
        if case .end = content { gap } else { nil }
    }
}

/// The Chat list's rows (`ChatListRow`), built from the memoized timeline, and the decisions the
/// table makes about them: what changed between two builds (`diff`), where the reader's place is
/// (`Anchor`), whether they are at the bottom, and when to page.
public enum ChatList {
    /// Between rows; between a tool call and the one it continues; above the first row and below
    /// the last (the column's vertical padding).
    public static let spacing = 18.0
    public static let followerGap = 4.0
    public static let leading = 22.0
    public static let trailing = 22.0

    public struct Input: Equatable, Sendable {
        public var timeline: ChatTimeline
        /// "Beginning of conversation" (paging found nothing older).
        public var header: Bool
        /// "Nothing here yet."
        public var empty: Bool
        /// Runs the reader opened, and the probe's "every run opens".
        public var openRuns: Set<Int>
        public var runsStartOpen: Bool
        /// The Working row while the agent works: since when, and its live output's tail.
        public var working: Working?

        public struct Working: Equatable, Sendable {
            public var since: String?
            public var liveOutput: String?
            public init(since: String?, liveOutput: String?) {
                self.since = since
                self.liveOutput = liveOutput
            }
        }

        public init(timeline: ChatTimeline, header: Bool = false, empty: Bool = false, openRuns: Set<Int> = [],
                    runsStartOpen: Bool = false, working: Working? = nil) {
            self.timeline = timeline
            self.header = header
            self.empty = empty
            self.openRuns = openRuns
            self.runsStartOpen = runsStartOpen
            self.working = working
        }
    }

    public static func rows(_ input: Input) -> [ChatListRow] {
        var rows: [ChatListRow] = []
        func add(_ id: ChatListRow.ID, _ content: ChatListRow.Content, follower: Bool = false) {
            let gap = rows.isEmpty ? leading : follower ? followerGap : spacing
            rows.append(ChatListRow(id: id, content: content, gap: gap))
        }
        let timeline = input.timeline
        if input.header { add(.header, .header) }
        if input.empty { add(.empty, .empty) }
        for row in timeline.rows {
            if timeline.dayBreaks.contains(row.id) { add(.day(row.id), .day(ts: row.ts)) }
            switch row {
            case let .item(item):
                add(.row(item.id), .item(item), follower: timeline.toolFollowers.contains(item.id))
            case let .activity(id, items):
                let open = input.runsStartOpen || input.openRuns.contains(id)
                add(.row(id), .run(id: id, items: items, open: open))
                guard open else { continue }
                for item in items {
                    add(.runItem(item.id), .item(item), follower: timeline.toolFollowers.contains(item.id))
                }
            }
        }
        if let working = input.working {
            add(.working, .working(since: working.since, liveOutput: working.liveOutput))
        }
        rows.append(ChatListRow(id: .end, content: .end, gap: trailing))
        return rows
    }

    // MARK: - Changes

    /// What turns one build into the next, for the table: rows gone (indexes in the old list),
    /// rows new (indexes in the new list), and rows kept whose content changed (new indexes).
    /// Kept rows keep their order — rows arrive above (a page) or below (the agent), and go from
    /// either end — so this is exact; anything else (or a repeated id) is `reloadAll`.
    public struct Diff: Equatable, Sendable {
        public var removed = IndexSet()
        public var inserted = IndexSet()
        public var changed = IndexSet()
        public var reloadAll = false

        public init(removed: IndexSet = [], inserted: IndexSet = [], changed: IndexSet = [], reloadAll: Bool = false) {
            self.removed = removed
            self.inserted = inserted
            self.changed = changed
            self.reloadAll = reloadAll
        }

        public var isEmpty: Bool { removed.isEmpty && inserted.isEmpty && changed.isEmpty && !reloadAll }
    }

    public static func diff(old: [ChatListRow], new: [ChatListRow]) -> Diff {
        var newIndex: [ChatListRow.ID: Int] = [:]
        newIndex.reserveCapacity(new.count)
        for (i, row) in new.enumerated() where newIndex.updateValue(i, forKey: row.id) != nil {
            return Diff(reloadAll: true)
        }
        var diff = Diff()
        var seen: Set<ChatListRow.ID> = []
        var lastKept = -1
        for (i, row) in old.enumerated() {
            guard seen.insert(row.id).inserted else { return Diff(reloadAll: true) }
            guard let j = newIndex[row.id] else {
                diff.removed.insert(i)
                continue
            }
            guard j > lastKept else { return Diff(reloadAll: true) }
            lastKept = j
            if new[j] != row { diff.changed.insert(j) }
        }
        for (j, row) in new.enumerated() where !seen.contains(row.id) { diff.inserted.insert(j) }
        return diff
    }

    // MARK: - The reader's place

    /// The reader's place: the rows in the viewport, each with how far its top is from the
    /// viewport's, nearest the viewport's middle first. After a change — a page prepended, a row
    /// measured — the viewport is moved so the first of them still shown is that far from it again.
    /// The middle, not the top: the row cut by the top edge may be one a change removes (the day
    /// divider above the first row moves up to the page prepended above it) or a small one, and
    /// it is the middle the reader reads. Several, so one removed still leaves the others.
    public struct Anchor: Equatable, Sendable {
        public struct Row: Equatable, Sendable {
            public var id: ChatListRow.ID
            public var offset: Double

            public init(id: ChatListRow.ID, offset: Double) {
                self.id = id
                self.offset = offset
            }
        }

        public var rows: [Row]

        public init(rows: [Row]) { self.rows = rows }

        /// From the rows' heights (in order) and the viewport: every row reaching into
        /// `viewportTop ..< viewportTop + viewportHeight` (at least one), the one holding the
        /// viewport's middle first, then the others by how far their middles are from it. Nil when
        /// no row does.
        public static func capture(ids: [ChatListRow.ID], heights: [Double], viewportTop: Double,
                                   viewportHeight: Double) -> Anchor? {
            let middle = viewportTop + viewportHeight / 2
            var y = 0.0
            var found: [(row: Row, distance: Double)] = []
            for (id, h) in zip(ids, heights) {
                if y + h > viewportTop {
                    if !found.isEmpty, y >= viewportTop + viewportHeight { break }
                    let distance = y <= middle && middle < y + h ? -1 : abs(y + h / 2 - middle)
                    found.append((Row(id: id, offset: y - viewportTop), distance))
                }
                y += h
            }
            guard !found.isEmpty else { return nil }
            return Anchor(rows: found.enumerated().sorted {
                ($0.element.distance, $0.offset) < ($1.element.distance, $1.offset)
            }.map(\.element.row))
        }

        /// Where the viewport's top goes for the first of its rows still shown to be back at its
        /// offset; nil when none is (the caller keeps the viewport where it is).
        public func viewportTop(ids: [ChatListRow.ID], heights: [Double]) -> Double? {
            var tops: [ChatListRow.ID: Double] = [:]
            var y = 0.0
            for (id, h) in zip(ids, heights) {
                tops[id] = y
                y += h
            }
            for row in rows {
                if let top = tops[row.id] { return top - row.offset }
            }
            return nil
        }
    }

    /// Within 40 pt of the bottom counts as at the bottom: the jump button, following the tail and
    /// the bottom pin all ask this.
    public static func atBottom(top: Double, bottomTop: Double) -> Bool { bottomTop - top <= 40 }

    /// Near the top of a chat the reader scrolled up through: read the next older page a screen and
    /// a half ahead, so it is there before they reach the top.
    public static func nearTop(top: Double, viewport: Double) -> Bool { top < max(60, viewport * 1.5) }
}

/// The Chat list's row heights, measured once per row content and column (`Key`): a row is asked
/// for its height again only when its content changed (a streaming reply, a tool's status, an
/// answered card) or the key did (a new width, Settings → Chat's row choices).
public struct ChatListHeights: Sendable {
    public typealias Key = ChatWindow.Key

    public private(set) var key: Key?
    private var measured: [ChatListRow.ID: (row: ChatListRow, height: Double)] = [:]

    public init() {}

    /// A new key forgets every height (they were for another width or other choices). True when it
    /// changed.
    @discardableResult
    public mutating func use(_ key: Key) -> Bool {
        guard key != self.key else { return false }
        self.key = key
        measured = [:]
        return true
    }

    /// The height `row` measured at, if it was measured with this very content.
    public func height(of row: ChatListRow) -> Double? {
        if let fixed = row.fixedHeight { return fixed }
        guard let kept = measured[row.id], kept.row == row else { return nil }
        return kept.height
    }

    /// True when the height is new or differs from the one kept.
    @discardableResult
    public mutating func record(_ row: ChatListRow, height: Double) -> Bool {
        let old = measured[row.id]
        measured[row.id] = (row, height)
        return old?.height != height
    }

    public func needsMeasure(_ row: ChatListRow) -> Bool { height(of: row) == nil }

    /// A stand-in until a row is measured: about right, so the scroller and the reader's place move
    /// little when the real height comes in (the place is kept either way, `ChatList.Anchor`).
    public static func estimate(_ row: ChatListRow, width: Double) -> Double {
        let lines = { (text: String, size: Double) -> Double in
            let perLine = max(20, width / (size * 0.52))
            return text.split(separator: "\n", omittingEmptySubsequences: false)
                .reduce(0) { $0 + max(1, (Double($1.count) / perLine).rounded(.up)) }
        }
        let body: Double = switch row.content {
        case .header: 14
        case .empty: 70
        case .day: 22
        case .end: 0
        case .run: 26
        case let .working(_, output): 30 + (output == nil ? 0 : 110)
        case let .item(item):
            switch item {
            case let .prompt(_, text, _, _): 18 + 22 + lines(text, 14) * 20
            case let .reply(_, text, _): 21 + lines(text, 14) * 20
            case let .notice(_, text, _), let .hook(_, text, _): lines(text, 12.5) * 17
            case .tool: 30
            case .usage: 20
            case let .ask(_, questions, _, open, _): open ? 120 + Double(questions.count) * 160
                : 20 + Double(questions.count) * 34
            case let .needs(_, _, _, open): open ? 110 : 0
            }
        }
        return row.gap + body
    }

    /// Forget the heights of rows no longer shown once there are more than `bound` of them: a page
    /// dropped and paged in again keeps its heights (ids are stable within a transcript).
    public mutating func retain(only ids: Set<ChatListRow.ID>, bound: Int = 3000) {
        if measured.count > ids.count + bound { measured = measured.filter { ids.contains($0.key) } }
    }

    /// Another transcript, or the chat was cleared: ids may be reused.
    public mutating func forgetAll() { measured = [:] }

    public var count: Int { measured.count }
}
