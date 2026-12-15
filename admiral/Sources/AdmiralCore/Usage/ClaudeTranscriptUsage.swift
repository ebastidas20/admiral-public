import Foundation

/// A Claude (PTY) tab's usage, read from its transcript: every assistant line carries the
/// request's `message.usage` and `message.model`. Claude Code writes one line per content block,
/// each with the same `message.id` and usage, so a message is counted once, by its id. A
/// subagent's own lines (`isSidechain`) are not this conversation's and never count.
public enum ClaudeTranscriptUsage {
    /// The model Claude Code writes on messages it made itself (an API error, an interrupt).
    static let syntheticModel = "<synthetic>"

    /// One request's tokens, from an assistant line; nil for anything else.
    static func request(_ obj: [String: Any]) -> (id: String?, row: TurnTokens.ModelTokens)? {
        guard obj["type"] as? String == "assistant", obj["isSidechain"] as? Bool != true,
              let message = obj["message"] as? [String: Any],
              let usage = message["usage"] as? [String: Any],
              let model = message["model"] as? String, model != syntheticModel else { return nil }
        func int(_ key: String) -> Int { (usage[key] as? NSNumber)?.intValue ?? 0 }
        let input = int("input_tokens"), read = int("cache_read_input_tokens")
        let write = int("cache_creation_input_tokens"), output = int("output_tokens")
        return (message["id"] as? String,
                .init(model: model, total: input + read + write + output, input: input, output: output,
                      cacheRead: read, cacheWrite: write))
    }

    /// The context an assistant line's request carried: what it sent (input, cache read and
    /// cache creation — never its output), its model, and the line's time. The window size is
    /// unknown (0): a transcript never says it.
    public static func context(_ obj: [String: Any]) -> ContextUsage? {
        guard let row = request(obj)?.row else { return nil }
        let at = (obj["timestamp"] as? String).flatMap(ChatHistory.date) ?? Date()
        return ContextUsage(used: row.input + row.cacheRead + row.cacheWrite, size: 0, model: row.model, asOf: at)
    }

    /// Whether `reading` becomes the conversation's context after `previous`. Not a side-model
    /// request: one on another model that carried under 10% of the last main reading (a Haiku
    /// title or summary call), which says nothing about this conversation's window and would make
    /// the chip flicker down to it.
    public static func replaces(_ previous: ContextUsage?, with reading: ContextUsage) -> Bool {
        guard let previous, reading.model != previous.model else { return true }
        return reading.used * 10 >= previous.used
    }

    /// A Claude tab's context across its transcript's requests: each reading replaces the last
    /// (`replaces`), except a side-model one. A side model seen on two readings in a row is the
    /// conversation's model now (a `/clear` then `/model haiku`): it is taken, so the chip never
    /// freezes on the old, larger value.
    public struct ContextTracker: Sendable, Equatable {
        public private(set) var context: ContextUsage?
        /// The model of a side-model reading just skipped; taken if the next reading is on it too.
        private var skippedModel: String?

        public init() {}

        public mutating func read(_ reading: ContextUsage) {
            if ClaudeTranscriptUsage.replaces(context, with: reading)
                || (skippedModel != nil && reading.model == skippedModel) {
                context = reading
                skippedModel = nil
            } else {
                skippedModel = reading.model
            }
        }
    }

    /// One turn's requests, from its prompt to its `turn_duration` line.
    struct Turn {
        /// Each message's row by its id (a later line for the same id replaces it), in first-seen order.
        private var rows: [(id: String?, row: TurnTokens.ModelTokens)] = []

        mutating func add(_ obj: [String: Any]) {
            guard let request = request(obj) else { return }
            if let id = request.id, let i = rows.firstIndex(where: { $0.id == id }) {
                rows[i].row = request.row
            } else {
                rows.append(request)
            }
        }

        /// The turn's tokens: one row per model (largest first), the totals their sum (as for an
        /// ACP turn). Nil when the turn made no request.
        var tokens: TurnTokens? {
            guard !rows.isEmpty else { return nil }
            var byModel: [String: TurnTokens.ModelTokens] = [:]
            var order: [String] = []
            for (_, r) in rows {
                if var sum = byModel[r.model] {
                    sum.total += r.total; sum.input += r.input; sum.output += r.output
                    sum.cacheRead += r.cacheRead; sum.cacheWrite += r.cacheWrite
                    byModel[r.model] = sum
                } else {
                    byModel[r.model] = r
                    order.append(r.model)
                }
            }
            let models = order.compactMap { byModel[$0] }.sorted { $0.total > $1.total }
            return TurnTokens(
                total: models.reduce(0) { $0 + $1.total },
                input: models.reduce(0) { $0 + $1.input },
                output: models.reduce(0) { $0 + $1.output },
                cacheRead: models.reduce(0) { $0 + $1.cacheRead },
                cacheWrite: models.reduce(0) { $0 + $1.cacheWrite },
                byModel: models)
        }
    }
}
