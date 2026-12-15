import Foundation

/// One tab's context window as last read: an ACP tab's from its agent (`usage_update {used, size}`
/// and `_meta["_claude/model"]`), a Claude tab's from its transcript's last request
/// (`ClaudeTranscriptUsage.context`, size 0: unknown). `used` is what is in the context now — it
/// drops after a compaction. `asOf` is when the reading was taken.
public struct ContextUsage: Hashable, Sendable {
    public var used: Int
    /// The window's size in tokens; 0 when unknown (a Claude tab).
    public var size: Int
    public var model: String?
    public var asOf: Date

    public init(used: Int, size: Int, model: String?, asOf: Date = .distantPast) {
        self.used = used
        self.size = size
        self.model = model
        self.asOf = asOf
    }

    public var left: Int { max(size - used, 0) }

    /// Used, rounded, as a percent of the window; nil when its size is unknown.
    public var percent: Int? {
        size > 0 ? Int((Double(used) * 100 / Double(size)).rounded()) : nil
    }

    /// The same numbers, whenever each was read.
    public func sameReading(_ other: ContextUsage) -> Bool {
        used == other.used && size == other.size && model == other.model
    }

    /// Close to auto-compact: at most `warnPercent`% of the window left. Headroom, not fill, so a
    /// model switch to a smaller window re-evaluates at once. An unknown size never warns. The
    /// agent does not send its compaction trigger, so this is an approximation.
    public func nearCompact(warnPercent: Int) -> Bool {
        size > 0 && left * 100 <= size * warnPercent
    }

    /// The status bar chip's value: "230k / 1M", or "458k" when the window size is unknown.
    /// Never a percent (that is in `hoverText`).
    public var chipText: String {
        size > 0 ? "\(Self.tokens(used)) / \(Self.tokens(size))" : Self.tokens(used)
    }

    /// How long a compaction is mentioned after it completed.
    public static let compactionShown: TimeInterval = 10 * 60

    /// The chip's tooltip and accessibility label (and the sidebar's), one fact per line:
    ///
    ///     Context — this conversation
    ///     230k of 1M tokens used (23%)
    ///     ~770k left before auto-compact
    ///     Model: Opus · as of 13:02
    ///
    /// Near compact (`warnPercent`, nil = the warning is off) line 3 says the agent will compact
    /// soon; within `compactionShown` of a compaction line 2 says when, and line 3 goes; an unknown
    /// size says what was in the last request and that no warning is possible; an agent that is not
    /// running makes the last line the reading's time and that.
    public func hoverText(now: Date, compactedAt: Date?, running: Bool, warnPercent: Int?,
                          formatTime: (Date) -> String) -> String {
        var lines = ["Context \u{2014} this conversation"]
        let compacted = compactedAt.flatMap { now.timeIntervalSince($0) <= Self.compactionShown ? $0 : nil }
        let suffix = compacted.map { " \u{2014} compacted \(formatTime($0))" } ?? ""
        if let percent {
            lines.append("\(Self.tokens(used)) of \(Self.tokens(size)) tokens used (\(percent)%)" + suffix)
            if compacted == nil {
                lines.append(warnPercent.map(nearCompact) == true
                    ? "~\(Self.tokens(left)) left \u{2014} the agent will compact soon"
                    : "~\(Self.tokens(left)) left before auto-compact")
            }
        } else {
            lines.append("\(Self.tokens(used)) tokens in the last request" + suffix)
            if compacted == nil { lines.append("Window size unknown, so no compact warning") }
        }
        if !running {
            lines.append("Last reading \(formatTime(asOf)) \u{00B7} the agent isn't running")
        } else if let model = Self.modelLabel(model) {
            lines.append("Model: \(model) \u{00B7} as of \(formatTime(asOf))")
        } else {
            lines.append("As of \(formatTime(asOf))")
        }
        return lines.joined(separator: "\n")
    }

    /// 999, 1.2k, 230k, 1M, 1.5M.
    public static func tokens(_ n: Int) -> String {
        func trimmed(_ v: Double, _ unit: String) -> String {
            let one = (v * 10).rounded() / 10
            return (one == one.rounded() ? String(Int(one)) : String(format: "%.1f", one)) + unit
        }
        switch n {
        case ..<1_000: return "\(n)"
        case ..<10_000: return trimmed(Double(n) / 1_000, "k")
        case ..<1_000_000: return "\(Int((Double(n) / 1_000).rounded()))k"
        default: return trimmed(Double(n) / 1_000_000, "M")
        }
    }

    /// "claude-opus-5-5" → "Opus"; an id with no known family is shown as it is.
    public static func modelLabel(_ id: String?) -> String? {
        guard let id, !id.isEmpty else { return nil }
        let parts = id.lowercased().split(separator: "-")
        for family in ["opus", "sonnet", "haiku", "fable"] where parts.contains(Substring(family)) {
            return family.prefix(1).uppercased() + family.dropFirst()
        }
        return id
    }
}

/// What one ACP turn spent, from its `session/prompt` result: one row per model
/// (`_meta.quota.model_usage`, largest first, per turn) and the totals, which are the SUM of those
/// rows. Without rows the totals come from `_meta.quota.token_count`, then the result's `usage`;
/// those two report the turn's last query (its context), not what the turn spent.
public struct TurnTokens: Equatable, Sendable, Codable {
    public struct ModelTokens: Equatable, Sendable, Codable {
        public var model: String
        public var total: Int, input: Int, output: Int, cacheRead: Int, cacheWrite: Int

        public var summary: String {
            "\(ContextUsage.tokens(output)) out · \(ContextUsage.tokens(cacheRead)) cached · "
                + "\(ContextUsage.tokens(total)) total"
        }
    }

    public var total: Int, input: Int, output: Int, cacheRead: Int, cacheWrite: Int
    public var byModel: [ModelTokens]

    /// "535 out · 60k cached · 115k total".
    public var summary: String {
        "\(ContextUsage.tokens(output)) out · \(ContextUsage.tokens(cacheRead)) cached · "
            + "\(ContextUsage.tokens(total)) total"
    }

    public static func parse(promptResult r: JSONValue) -> TurnTokens? {
        let quota = r["_meta"]?["quota"]
        func int(_ v: JSONValue?) -> Int {
            if case let .number(n)? = v { return JSONValue.safeInt(n) ?? 0 }
            return 0
        }
        let rows: [ModelTokens] = (quota?["model_usage"]?.arrayValue ?? []).compactMap { row in
            guard let model = row["model"]?.stringValue, let c = row["token_count"] else { return nil }
            return ModelTokens(
                model: model,
                total: int(c["totalTokens"]),
                input: int(c["inputTokens"]),
                output: int(c["outputTokens"]),
                cacheRead: int(c["cachedInputTokens"]),
                cacheWrite: int(c["cachedWriteTokens"]))
        }.sorted { $0.total > $1.total }
        if !rows.isEmpty {
            return TurnTokens(
                total: rows.reduce(0) { $0 + $1.total },
                input: rows.reduce(0) { $0 + $1.input },
                output: rows.reduce(0) { $0 + $1.output },
                cacheRead: rows.reduce(0) { $0 + $1.cacheRead },
                cacheWrite: rows.reduce(0) { $0 + $1.cacheWrite },
                byModel: rows)
        }
        if let c = quota?["token_count"] {
            return TurnTokens(
                total: int(c["totalTokens"]),
                input: int(c["inputTokens"]),
                output: int(c["outputTokens"]),
                cacheRead: int(c["cachedInputTokens"]),
                cacheWrite: int(c["cachedWriteTokens"]),
                byModel: rows)
        }
        guard let u = r["usage"], u["totalTokens"] != nil else { return nil }
        return TurnTokens(
            total: int(u["totalTokens"]),
            input: int(u["inputTokens"]),
            output: int(u["outputTokens"]),
            cacheRead: int(u["cachedReadTokens"]),
            cacheWrite: int(u["cachedWriteTokens"]),
            byModel: rows)
    }
}

/// claude-agent-acp's `_meta["_claude/rateLimit"]` (the SDK's rate-limit event): the weekly window
/// as Pedro's pills read it. `unifiedWindows.seven_day.utilization` is 0–1 on the wire; a
/// `WeeklyUsage` is 0–100. Nil when the event carries no weekly window.
public enum AcpRateLimit {
    public static func weekly(_ rateLimit: JSONValue?) -> WeeklyUsage? {
        guard let week = rateLimit?["unifiedWindows"]?["seven_day"],
              case let .number(fraction)? = week["utilization"], fraction.isFinite, fraction >= 0,
              case let .number(reset)? = week["resetsAt"] else { return nil }
        return WeeklyUsage(utilization: fraction * 100, resetsAt: Date(timeIntervalSince1970: reset))
    }
}

/// Settings → Chat "Usage", decided from these readers only.
public enum ChatUsageSettings {
    public enum TurnTokensMode: String, CaseIterable, Sendable { case off, collapsed, expanded }

    public static let contextReadoutKey = "admiral.chat.contextReadout"
    public static let compactWarningKey = "admiral.chat.compactWarning"
    public static let compactWarnPercentKey = "admiral.chat.compactWarnPercent"
    public static let turnTokensKey = "admiral.chat.turnTokens"

    public static func contextReadout(in d: UserDefaults) -> Bool {
        d.object(forKey: contextReadoutKey) as? Bool ?? true
    }

    public static func compactWarning(in d: UserDefaults) -> Bool {
        d.object(forKey: compactWarningKey) as? Bool ?? true
    }

    /// 1…50; default 15.
    public static func compactWarnPercent(in d: UserDefaults) -> Int {
        min(max(d.object(forKey: compactWarnPercentKey) as? Int ?? 15, 1), 50)
    }

    public static func turnTokens(in d: UserDefaults) -> TurnTokensMode {
        d.string(forKey: turnTokensKey).flatMap(TurnTokensMode.init(rawValue:)) ?? .collapsed
    }
}

extension JSONValue {
    /// An agent-supplied number as an `Int`; nil for NaN, infinity or anything out of range
    /// (`Int(_:)` traps on those).
    static func safeInt(_ n: Double) -> Int? {
        n.isFinite ? Int(exactly: n.rounded()) : nil
    }
}
