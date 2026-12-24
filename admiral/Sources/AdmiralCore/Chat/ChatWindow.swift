import Foundation

/// Which rows of a long chat are drawn, and the measured height every row keeps when it is not.
///
/// The chat column is an eager stack — paging's restore needs exact heights, which a lazy stack
/// only estimates. But an eager stack lays out, and exposes to accessibility, every row on every
/// pass, and a long conversation has hundreds. So each row is measured once as it is drawn, and a
/// row far from the visible range is drawn as a clear spacer of exactly that height: the content
/// keeps its exact size (the restore, the bottom pin and the scroll position see no change), while
/// only the rows near the reader cost layout and text.
///
/// Heights belong to one width and one set of row choices (`Key`). On a change of those every row
/// is drawn again (the view's part): a row whose height changed reports it, and one whose height
/// did not keeps a height that is still right — so nothing is forgotten, and no row is left
/// waiting for a measurement that a view reporting only changes would never send.
public struct ChatWindow: Equatable, Sendable {
    /// What the measured heights depend on besides the rows themselves.
    /// `width` is the column's own (capped unless full width): a full-width switch that leaves it
    /// as it was changes nothing.
    public struct Key: Equatable, Sendable {
        public var width: Double
        public var options: ChatTimeline.Options

        public init(width: Double, options: ChatTimeline.Options) {
            self.width = width
            self.options = options
        }
    }

    public private(set) var key: Key?
    public private(set) var heights: [Int: Double] = [:]

    public init() {}

    /// A new width or new row choices. True when it is a change from a known key (then every row
    /// must be drawn again); the first key is only noted.
    @discardableResult
    public mutating func reset(for key: Key) -> Bool {
        guard key != self.key else { return false }
        defer { self.key = key }
        return self.key != nil
    }

    /// A row's measured height. Returns the height it replaces when it changed (nil for a first
    /// measurement or the same height).
    @discardableResult
    public mutating func record(_ id: Int, height: Double) -> Double? {
        let old = heights[id]
        guard old != height else { return nil }
        heights[id] = height
        return old
    }

    /// The top of row `id` in the column, from the heights of the rows above it, `leading` being
    /// the top of the first row. Nil when a row above it (or itself) is not measured.
    public func top(of id: Int, in ids: [Int], spacing: Double, leading: Double) -> Double? {
        var y = leading
        for row in ids {
            if row == id { return y }
            guard let h = heights[row] else { return nil }
            y += h + spacing
        }
        return nil
    }

    /// The rows to draw: every row not yet measured, and every row within `margin` of the visible
    /// range `top ..< top + height`. While any row is unmeasured, nothing drawn is let go (`keep`):
    /// the positions below an unmeasured row are not known yet, and a row let go on a guess could
    /// blank what the reader is looking at.
    /// `always`: rows drawn wherever they are (`ChatTimeline.alwaysDrawn`).
    public func drawn(ids: [Int], keep: Set<Int>, always: Set<Int> = [], spacing: Double, leading: Double,
                      top: Double, height: Double, margin: Double) -> Set<Int> {
        let unmeasured = ids.filter { heights[$0] == nil }
        if !unmeasured.isEmpty { return keep.union(unmeasured).union(always) }
        let low = top - margin, high = top + height + margin
        var drawn = always.intersection(ids)
        var y = leading
        for id in ids {
            let h = heights[id] ?? 0
            if y + h >= low, y <= high { drawn.insert(id) }
            y += h + spacing
        }
        return drawn
    }

    /// Another transcript, or the chat was cleared: ids may be reused, so no height still holds.
    public mutating func forgetAll() { heights = [:] }

    /// Forget the heights of rows no longer in the chat once there are more than `bound` of them:
    /// a page of history dropped and paged in again keeps its heights (ids are stable within a
    /// transcript), so it comes back as spacers of the right size, with nothing to re-measure.
    public mutating func retain(only ids: Set<Int>, bound: Int = 3000) {
        if heights.count > ids.count + bound { heights = heights.filter { ids.contains($0.key) } }
    }
}
