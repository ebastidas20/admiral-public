import Foundation

/// What the Chat view draws, derived once from what it shows: the history paged in and the live
/// window merged (`ChatHistory.merged`), the items that open a new day (`dayBreaks`, one date
/// parse per item), and the tool calls drawn tight against the one above (`toolRunFollowers`).
///
/// The view's body is evaluated far more often than these change — on every publish of the app
/// model, while the agent works — so it asks a `Memo` instead of deriving them each time.
public struct ChatTimeline: Equatable, Sendable {
    public let items: [ChatItem]
    public let dayBreaks: Set<Int>
    public let toolFollowers: Set<Int>

    public init(history: [ChatItem], live: [ChatItem], calendar: Calendar = .current,
                date: ((ChatItem) -> Date?)? = nil) {
        items = ChatHistory.merged(history: history, live: live)
        dayBreaks = ChatHistory.dayBreaks(items, calendar: calendar,
                                          date: date ?? { ChatHistory.date($0.ts) })
        toolFollowers = ChatHistory.toolRunFollowers(items, dayBreaks: dayBreaks)
    }

    /// The last timeline built, handed back while its inputs are unchanged. Comparing the inputs
    /// is cheap when they are unchanged: an array compares equal to a copy of itself by storage,
    /// before any element is looked at.
    public final class Memo {
        private let calendar: Calendar
        private let parse: (String) -> Date?
        private var kept: (history: [ChatItem], live: [ChatItem], timeline: ChatTimeline)?
        /// Each item's parsed time, by id: an item's time never changes once shown, so a rebuild (an
        /// append while the agent writes) parses only the new items' times, never all of them.
        private var dates: [Int: Date?] = [:]
        /// How many timelines it has built, and how many times it parsed (for tests).
        public private(set) var builds = 0
        public private(set) var parses = 0

        public init(calendar: Calendar = .current, parse: @escaping (String) -> Date? = ChatHistory.date) {
            self.calendar = calendar
            self.parse = parse
        }

        public func timeline(history: [ChatItem], live: [ChatItem]) -> ChatTimeline {
            if let kept, kept.history == history, kept.live == live { return kept.timeline }
            let timeline = ChatTimeline(history: history, live: live, calendar: calendar,
                                        date: { [self] item in self.date(of: item) })
            kept = (history, live, timeline)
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
