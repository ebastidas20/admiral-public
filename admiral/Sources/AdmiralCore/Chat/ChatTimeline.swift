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

    public init(history: [ChatItem], live: [ChatItem], calendar: Calendar = .current) {
        items = ChatHistory.merged(history: history, live: live)
        dayBreaks = ChatHistory.dayBreaks(items, calendar: calendar)
        toolFollowers = ChatHistory.toolRunFollowers(items, dayBreaks: dayBreaks)
    }

    /// The last timeline built, handed back while its inputs are unchanged. Comparing the inputs
    /// is cheap when they are unchanged: an array compares equal to a copy of itself by storage,
    /// before any element is looked at.
    public final class Memo {
        private let calendar: Calendar
        private var kept: (history: [ChatItem], live: [ChatItem], timeline: ChatTimeline)?
        /// How many timelines it has built (for tests).
        public private(set) var builds = 0

        public init(calendar: Calendar = .current) { self.calendar = calendar }

        public func timeline(history: [ChatItem], live: [ChatItem]) -> ChatTimeline {
            if let kept, kept.history == history, kept.live == live { return kept.timeline }
            let timeline = ChatTimeline(history: history, live: live, calendar: calendar)
            kept = (history, live, timeline)
            builds += 1
            return timeline
        }
    }
}
