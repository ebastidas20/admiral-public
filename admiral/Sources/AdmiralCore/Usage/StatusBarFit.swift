import Foundation

/// How the console's status bar keeps to one line at any width the window allows (down to
/// about 426 pt: the minimum window with the sidebar expanded and the Footprint panel open).
///
/// The bar is the tab's chips on the left (profile, folder, branch, …) and a right-end group
/// (the PR chips, then the weekly pace and percent pills). Short of room, in this order:
/// 1. the left chips are cut toward a comfortable width (about 20 characters, `comfortWidth`);
/// 2. the right end gives up one thing at a time (`steps`): the pace's words, then the percent
///    pill (its figure stays in the pace pill's tooltip), then the PR chips fold to one `PR #n`
///    (the pace taking back its words if they then fit; the percent never comes back over a
///    folded PR: the PR's readiness outranks it);
/// 3. the left chips are cut further, each down to `cutFloor` (its icon and about 4
///    characters), and a chip short of that shows its icon alone, its value in its tooltip. A
///    short word (`isCut` false, such as the profile's `default`) is never cut: whole or icon
///    alone. A chip that must not shrink at all (the checklist's `2/5`) has its least width
///    equal to its ideal.
public enum StatusBarFit {
    /// About 20 characters of an 11 pt chip, icon and padding included.
    public static let comfortWidth: Double = 150
    /// The least a cut chip's text is drawn at: its icon and about 4 characters around the
    /// ellipsis (`feat…pill`). Under it the chip shows its icon alone.
    public static let cutFloor: Double = 72
    /// Between two chips.
    public static let spacing: Double = 8
    /// The least room between the last left chip and the right-end group.
    public static let trailingGap: Double = 16

    /// Whether a chip's text may be cut in the middle short of room. A word of 8 characters or
    /// fewer is not: `d…ault` saves a few points and reads as a typo.
    public static func isCut(_ text: String) -> Bool { text.count > 8 }

    /// The left chips' roles that decide how they shrink (the others are named for the probe's
    /// record only).
    public enum Role {
        /// The checklist's `2/5`: "2/…" would say nothing.
        public static let checklist = "checklist"
        /// The tab's context, `230k / 1M`: a number cut in the middle misreads.
        public static let context = "context"
    }

    /// How a left chip gives up width short of room.
    public enum Shrink: Equatable, Sendable {
        /// Its text cut in the middle down to `cutFloor`, then its icon alone.
        case cut
        /// Whole, or its icon alone (the value in its tooltip).
        case wholeOrIcon
        /// Never: always whole.
        case never
    }

    /// Decided once, here: the checklist never shrinks, the context value and a short word
    /// (`isCut` false) are whole or icon alone, anything else is cut.
    public static func shrink(role: String, text: String) -> Shrink {
        switch role {
        case Role.checklist: return .never
        case Role.context: return .wholeOrIcon
        default: return isCut(text) ? .cut : .wholeOrIcon
        }
    }

    /// One left chip's widths: drawn whole at `ideal`, its text cut down to `floor`, and under
    /// that its icon alone, at `least`.
    public struct Chip: Equatable, Sendable {
        public var least: Double
        public var ideal: Double
        /// The least width its text is drawn at. `ideal` for a chip whose text is never cut
        /// (whole or icon alone); `least` (the default) for one with no icon-only form.
        public var floor: Double

        public init(least: Double, ideal: Double, floor: Double? = nil) {
            self.least = least
            self.ideal = max(least, ideal)
            self.floor = min(self.ideal, max(least, floor ?? least))
        }

        /// What the chip keeps before the right end gives anything up.
        public var comfort: Double { max(floor, min(ideal, StatusBarFit.comfortWidth)) }

        /// The chip drawn as its icon alone.
        var iconOnly: Chip { Chip(least: least, ideal: least) }
    }

    /// One way to draw the right end, widest first.
    public struct Step: Hashable, Sendable {
        /// The PR as one `PR #n` chip instead of its status chips.
        public var prFolded: Bool
        /// The pace pill as chevrons only.
        public var paceCompact: Bool
        /// The percent pill drawn beside the pace.
        public var showsPercent: Bool

        public init(prFolded: Bool, paceCompact: Bool, showsPercent: Bool) {
            self.prFolded = prFolded
            self.paceCompact = paceCompact
            self.showsPercent = showsPercent
        }
    }

    /// The right end's steps, widest first; each gives up one more thing. Empty when there is
    /// neither a PR nor the usage pills.
    public static func steps(hasPR: Bool, showsUsage: Bool) -> [Step] {
        switch (hasPR, showsUsage) {
        case (false, false):
            return []
        case (true, false):
            return [Step(prFolded: false, paceCompact: false, showsPercent: false),
                    Step(prFolded: true, paceCompact: false, showsPercent: false)]
        case (false, true):
            return [Step(prFolded: false, paceCompact: false, showsPercent: true),
                    Step(prFolded: false, paceCompact: true, showsPercent: true),
                    Step(prFolded: false, paceCompact: true, showsPercent: false)]
        case (true, true):
            // Once the PR is folded the pace may take back its words, but the percent stays out:
            // it is never on the bar while the PR's readiness is folded away.
            return steps(hasPR: false, showsUsage: true)
                + [Step(prFolded: true, paceCompact: false, showsPercent: false),
                   Step(prFolded: true, paceCompact: true, showsPercent: false)]
        }
    }

    /// The room offered to the right end out of `room` (the bar's width less the gaps between
    /// left chips and before the right end): all that is left once every left chip has its
    /// comfortable width.
    public static func trailingRoom(_ room: Double, chips: [Chip]) -> Double {
        max(0, room - chips.reduce(0) { $0 + $1.comfort })
    }

    /// Each left chip's width out of `room` (gaps already taken out): every chip whole when it
    /// all fits; else each cut toward its comfortable width, the room shared evenly; then toward
    /// its least. A chip that would be given less than its `floor` shows its icon alone (its
    /// least), the one furthest short first, and the room it frees goes to the others. Never
    /// under its least: the sum then passes `room` and the bar overflows.
    public static func widths(_ room: Double, chips: [Chip]) -> [Double] {
        var chips = chips
        while true {
            let widths = cut(room, chips: chips)
            let short = chips.indices.filter { widths[$0] > chips[$0].least + 0.001 && widths[$0] < chips[$0].floor - 0.001 }
            guard let worst = short.max(by: { chips[$0].floor - widths[$0] < chips[$1].floor - widths[$1] }) else {
                return widths
            }
            chips[worst] = chips[worst].iconOnly
        }
    }

    /// `widths` before any chip drops to its icon.
    static func cut(_ room: Double, chips: [Chip]) -> [Double] {
        let least = chips.map(\.least), comfort = chips.map(\.comfort), ideal = chips.map(\.ideal)
        let comfortTotal = comfort.reduce(0, +)
        if room >= comfortTotal { return fill(from: comfort, upTo: ideal, extra: room - comfortTotal) }
        return fill(from: least, upTo: comfort, extra: room - least.reduce(0, +))
    }

    /// Raises each of `from` toward its cap in `upTo`, sharing `extra` evenly among those still
    /// short (a chip that reaches its cap passes its share on).
    static func fill(from base: [Double], upTo cap: [Double], extra: Double) -> [Double] {
        var widths = base
        var left = max(0, extra)
        var open = Array(widths.indices).filter { widths[$0] < cap[$0] }
        while left > 0.001, !open.isEmpty {
            let share = left / Double(open.count)
            for i in open {
                let add = min(share, cap[i] - widths[i])
                widths[i] += add
                left -= add
            }
            open = open.filter { widths[$0] < cap[$0] - 0.001 }
        }
        return widths
    }
}
