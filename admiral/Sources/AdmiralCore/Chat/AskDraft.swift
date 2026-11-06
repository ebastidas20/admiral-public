import Foundation

/// A question card's answers while the user picks them: the inline card's and the overlay's
/// one state, so both follow the same rules. A single-select pick clears the typed Other, typing
/// Other clears a single-select pick, and a multi-select keeps both. The overlay's `step` moves
/// over the same answers, so going back and forth loses nothing.
public struct AskDraft: Equatable, Sendable {
    public let questions: [AskQuestion]
    public private(set) var picks: [Set<Int>]
    public private(set) var other: [String]
    /// The overlay's current question.
    public private(set) var step = 0

    public init(questions: [AskQuestion]) {
        self.questions = questions
        picks = Array(repeating: [], count: questions.count)
        other = Array(repeating: "", count: questions.count)
    }

    /// Several questions are answered one at a time in the overlay; a single one stays the
    /// inline card. The one place that decides it.
    public static func usesOverlay(_ questions: [AskQuestion]) -> Bool { questions.count > 1 }

    public func isPicked(_ q: Int, _ o: Int) -> Bool { picks.indices.contains(q) && picks[q].contains(o) }

    public func otherText(_ q: Int) -> String { other.indices.contains(q) ? other[q] : "" }

    public mutating func toggle(_ q: Int, _ o: Int) {
        guard questions.indices.contains(q), questions[q].options.indices.contains(o) else { return }
        if questions[q].multiSelect {
            if picks[q].contains(o) { picks[q].remove(o) } else { picks[q].insert(o) }
        } else {
            picks[q] = [o]
            other[q] = ""
        }
    }

    public mutating func setOther(_ q: Int, _ text: String) {
        guard questions.indices.contains(q) else { return }
        other[q] = text
        if !text.isEmpty, !questions[q].multiSelect { picks[q].removeAll() }
    }

    /// The picked labels in option order, then the typed text, joined with ", " (claude's joiner).
    public func answer(_ q: Int) -> String {
        guard questions.indices.contains(q) else { return "" }
        var labels = picks[q].sorted().map { questions[q].options[$0].label }
        let typed = other[q].trimmingCharacters(in: .whitespacesAndNewlines)
        if !typed.isEmpty { labels.append(typed) }
        return labels.joined(separator: ", ")
    }

    public var answers: [String] { questions.indices.map(answer) }
    public var isComplete: Bool { questions.indices.allSatisfy { !answer($0).isEmpty } }

    // MARK: - Steps

    public var isFirst: Bool { step == 0 }
    public var isLast: Bool { step >= questions.count - 1 }
    /// Next needs the current question answered.
    public var canAdvance: Bool { !answer(step).isEmpty }
    public var stepLabel: String { "\(step + 1) of \(questions.count)" }
    public mutating func next() { if canAdvance, !isLast { step += 1 } }
    public mutating func back() { if step > 0 { step -= 1 } }
}
