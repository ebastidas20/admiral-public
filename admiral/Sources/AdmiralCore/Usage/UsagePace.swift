import Foundation

/// The weekly limit's reading from Anthropic's usage endpoint (`GET /api/oauth/usage`,
/// `seven_day`): how much of the week is used, and when the window resets.
public struct WeeklyUsage: Equatable, Sendable {
    /// Percent of the weekly limit used (0–100, may pass 100).
    public let utilization: Double
    /// When the 7-day window ends and usage starts again from zero.
    public let resetsAt: Date

    public init(utilization: Double, resetsAt: Date) {
        self.utilization = utilization
        self.resetsAt = resetsAt
    }

    /// The `seven_day` block of the endpoint's body: `utilization_precise` when present, else
    /// `utilization`, and `resets_at`. Nil for anything else (no block, no number, no date).
    public static func parse(_ data: Data) -> WeeklyUsage? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let week = root["seven_day"] as? [String: Any],
              let used = number(week["utilization_precise"]) ?? number(week["utilization"]),
              used.isFinite, used >= 0,
              let stamp = week["resets_at"] as? String,
              let resetsAt = parseDate(stamp) else { return nil }
        return WeeklyUsage(utilization: used, resetsAt: resetsAt)
    }

    /// Whether the body says the login has no weekly usage at all: a JSON object whose
    /// `seven_day` is missing or null (a plan without a weekly limit). A `seven_day` block that
    /// does not parse, or a body that is not a JSON object, is a failed read instead.
    public static func reportsNoWeek(_ data: Data) -> Bool {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return false }
        return root["seven_day"] == nil || root["seven_day"] is NSNull
    }

    private static func number(_ value: Any?) -> Double? {
        guard let n = value as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() else { return nil }
        return n.doubleValue
    }

    /// ISO 8601 with an offset, with or without fractional seconds of any length
    /// (`2026-12-09T15:00:00.591000+00:00`).
    static func parseDate(_ text: String) -> Date? {
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = fractional.date(from: text) { return date }
        let plain = ISO8601DateFormatter()
        plain.formatOptions = [.withInternetDateTime]
        if let date = plain.date(from: text) { return date }
        // Fractions longer than the formatter takes: drop them (sub-second precision is noise here).
        let trimmed = text.replacingOccurrences(of: #"\.\d+"#, with: "", options: .regularExpression)
        return trimmed == text ? nil : plain.date(from: trimmed)
    }
}

/// How fast the week's limit is going: five levels from Slow to Too fast.
public enum PaceLevel: Int, CaseIterable, Sendable {
    case slow = 1, paced, ideal, fast, tooFast

    public var name: String {
        switch self {
        case .slow: return "Slow"
        case .paced: return "Paced"
        case .ideal: return "Ideal"
        case .fast: return "Fast"
        case .tooFast: return "Too fast"
        }
    }
}

/// Where this week's usage is heading if it keeps its rate so far. The window is the 7 days
/// ending at `resetsAt`; the rate is what has been used per day of it, and the projection
/// is that rate carried to the reset.
public struct UsagePace: Equatable, Sendable {
    public static let window: TimeInterval = 7 * 86_400
    /// The least of the window a projection is made from (~3.4 h). Just after a reset a few
    /// percent over a few minutes would project to thousands of percent: until this much of
    /// the week has gone, the rate is taken over this much instead — never a level from less.
    public static let minElapsedFraction = 0.02

    /// Percent used now.
    public let used: Double
    /// Percent the week ends at, at this rate (may pass 100).
    public let projected: Double
    public let level: PaceLevel
    /// For Fast and Too fast: how long before the reset the limit runs out (or, already out,
    /// how long until the reset). Nil when the week ends under the limit.
    public let earlyBy: TimeInterval?
    public let resetsAt: Date

    /// The pace at `now`, or nil when there is nothing to say: the window this reading
    /// describes is over (the next reading starts a new week).
    public static func project(_ usage: WeeklyUsage, now: Date) -> UsagePace? {
        let left = usage.resetsAt.timeIntervalSince(now)
        guard left > 0, usage.utilization.isFinite, usage.utilization >= 0 else { return nil }
        let used = usage.utilization
        let elapsed = min(1, max(minElapsedFraction, (window - left) / window))
        let projected = used / elapsed
        let daysLeft = left / 86_400
        if used >= 100 {
            return UsagePace(used: used, projected: projected, level: daysLeft < 1 ? .fast : .tooFast,
                             earlyBy: left, resetsAt: usage.resetsAt)
        }
        if projected < 100 {
            let level: PaceLevel = projected < 60 ? .slow : projected < 85 ? .paced : .ideal
            return UsagePace(used: used, projected: projected, level: level, earlyBy: nil, resetsAt: usage.resetsAt)
        }
        // The days the rest of the limit lasts at the rate so far (used per elapsed day),
        // taken from the days left: what is over is how early it runs out.
        let daysEarly = max(0, daysLeft - (100 - used) * (elapsed * 7) / used)
        return UsagePace(used: used, projected: projected, level: daysEarly < 1 ? .fast : .tooFast,
                         earlyBy: daysEarly * 86_400, resetsAt: usage.resetsAt)
    }

    /// Under this the limit is reached at the reset, give or take: "max at reset", not "max ~1h
    /// early" (the hour floor would overstate it).
    public static let atResetWithin: TimeInterval = 30 * 60

    /// The pill's words: "Ideal · ends ~95%", "Fast · max ~14h early", "Too fast · max 1.8d early",
    /// "Fast · max at reset".
    public var label: String { level.name + " · " + detail }

    /// The part after the level's name.
    public var detail: String {
        guard let earlyBy else { return "ends ~\(min(99, Int(projected.rounded())))%" }
        if reachesLimitAtReset { return "max at reset" }
        return "max " + Self.duration(earlyBy) + " early"
    }

    /// Still under the limit, and at this rate reaching it within `atResetWithin` of the reset.
    public var reachesLimitAtReset: Bool {
        guard let earlyBy, used < 100 else { return false }
        return earlyBy < Self.atResetWithin
    }

    /// Under a day in whole hours with a tilde (`~14h`, never `~0h`), else days to one decimal (`1.8d`).
    static func duration(_ seconds: TimeInterval) -> String {
        let days = seconds / 86_400
        if days < 1 { return "~\(max(1, Int((seconds / 3_600).rounded())))h" }
        return String(format: "%.1fd", days)
    }

    /// The same span in words, for a tooltip: "about 14 hours", "1.8 days".
    static func spokenDuration(_ seconds: TimeInterval) -> String {
        let days = seconds / 86_400
        if days < 1 {
            let hours = max(1, Int((seconds / 3_600).rounded()))
            return "about \(hours) hour\(hours == 1 ? "" : "s")"
        }
        return String(format: "%.1f days", days)
    }

    /// The percent pill: one decimal (`66.5%`).
    public static func percentLabel(_ used: Double) -> String { String(format: "%.1f%%", used) }
}
