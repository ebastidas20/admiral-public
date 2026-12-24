import Foundation

/// What the Chat view draws, derived once from what it shows: the history paged in and the live
/// window merged (`ChatHistory.merged`), the items that open a new day (`dayBreaks`, one date
/// parse per item), the tool calls drawn tight against the one above (`toolRunFollowers`), and
/// the rows the list draws (`ChatRows.build`: folded or not, turn tokens or not, per `Options`).
///
/// The view's body is evaluated far more often than these change — on every publish of the app
/// model, while the agent works — so it asks a `Memo` instead of deriving them each time.
public struct ChatTimeline: Equatable, Sendable {
    public let items: [ChatItem]
    public let dayBreaks: Set<Int>
    public let toolFollowers: Set<Int>
    public let rows: [ChatRow]
    /// Rows always drawn as themselves, however far from the reader (`ChatWindow`): an open card
    /// (a question, a permission) holds what the reader is typing or choosing, which a spacer would
    /// throw away; and the newest row, where the conversation moves.
    public let alwaysDrawn: Set<Int>

    /// Settings → Chat's choices that shape the rows.
    public struct Options: Equatable, Sendable {
        public var showActivity: Bool
        public var turnTokens: ChatUsageSettings.TurnTokensMode

        public init(showActivity: Bool = true, turnTokens: ChatUsageSettings.TurnTokensMode = .collapsed) {
            self.showActivity = showActivity
            self.turnTokens = turnTokens
        }
    }

    public init(history: [ChatItem], live: [ChatItem], options: Options = Options(),
                calendar: Calendar = .current, date: ((ChatItem) -> Date?)? = nil) {
        items = ChatHistory.merged(history: history, live: live)
        dayBreaks = ChatHistory.dayBreaks(items, calendar: calendar,
                                          date: date ?? { ChatHistory.date($0.ts) })
        toolFollowers = ChatHistory.toolRunFollowers(items, dayBreaks: dayBreaks)
        rows = ChatRows.build(items, showActivity: options.showActivity, dayBreaks: dayBreaks,
                              turnTokens: options.turnTokens)
        var always = Set(rows.compactMap { row -> Int? in
            guard case let .item(item) = row else { return nil }
            switch item {
            case let .ask(_, _, _, open, _), let .needs(_, _, _, open): return open ? item.id : nil
            default: return nil
            }
        })
        if let newest = rows.last { always.insert(newest.id) }
        alwaysDrawn = always
    }

    /// The last timeline built, handed back while its inputs are unchanged. Comparing the inputs
    /// is cheap when they are unchanged: an array compares equal to a copy of itself by storage,
    /// before any element is looked at.
    public final class Memo {
        private let calendar: Calendar
        private let parse: (String) -> Date?
        private var kept: (history: [ChatItem], live: [ChatItem], options: Options, timeline: ChatTimeline)?
        /// Each item's parsed time, by id: an item's time never changes once shown, so a rebuild (an
        /// append while the agent writes) parses only the new items' times, never all of them.
        private var dates: [Int: Date?] = [:]
        /// How many timelines it has built, and how many times it parsed (for tests).
        public private(set) var builds = 0
        public private(set) var parses = 0

        /// Another transcript, or the chat was cleared: item ids may be reused, so nothing kept
        /// by id still holds.
        public func reset() {
            kept = nil
            dates = [:]
        }

        public init(calendar: Calendar = .current, parse: @escaping (String) -> Date? = ChatHistory.date) {
            self.calendar = calendar
            self.parse = parse
        }

        public func timeline(history: [ChatItem], live: [ChatItem], options: Options = Options()) -> ChatTimeline {
            if let kept, kept.options == options, kept.history == history, kept.live == live {
                return kept.timeline
            }
            let timeline = ChatTimeline(history: history, live: live, options: options, calendar: calendar,
                                        date: { [self] item in self.date(of: item) })
            kept = (history, live, options, timeline)
            // Forget the times of items no longer shown (history dropped, a clear), now and then.
            if dates.count > 2 * timeline.items.count + 64 {
                let shown = Set(timeline.items.map(\.id))
                dates = dates.filter { shown.contains($0.key) }
            }
            builds += 1
            return timeline
        }

        private func date(of item: ChatItem) -> Date? {
            if let known = dates[item.id] { return known }
            parses += 1
            let parsed = parse(item.ts)
            dates[item.id] = parsed
            return parsed
        }
    }
}
