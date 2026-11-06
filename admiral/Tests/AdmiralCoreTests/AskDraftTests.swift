import XCTest
@testable import AdmiralCore

/// The answers a question card holds while the user picks — the inline card's and the
/// overlay's one state, so moving back and forth keeps them and the rules match.
final class AskDraftTests: XCTestCase {
    private let questions = [
        AskQuestion(question: "Which DB?", header: "DB",
                    options: [AskOption(label: "Postgres"), AskOption(label: "MySQL")]),
        AskQuestion(question: "Checks?", header: "Checks", multiSelect: true,
                    options: [AskOption(label: "lint"), AskOption(label: "test")]),
        AskQuestion(question: "Notes?", header: "Notes", options: []),
    ]

    func testSingleSelectAndOtherReplaceEachOther() {
        var d = AskDraft(questions: questions)
        d.toggle(0, 1)
        XCTAssertEqual(d.answer(0), "MySQL")
        d.setOther(0, "SQLite")
        XCTAssertEqual(d.answer(0), "SQLite", "typing Other clears a single pick")
        d.toggle(0, 0)
        XCTAssertEqual(d.answer(0), "Postgres", "a pick clears Other")
    }

    func testMultiSelectKeepsPicksInOptionOrderAndOther() {
        var d = AskDraft(questions: questions)
        d.toggle(1, 1); d.toggle(1, 0); d.setOther(1, "e2e")
        XCTAssertEqual(d.answer(1), "lint, test, e2e")
        d.toggle(1, 1)
        XCTAssertEqual(d.answer(1), "lint, e2e")
    }

    func testStepsKeepAnswersAndNeedOneToAdvance() {
        var d = AskDraft(questions: questions)
        XCTAssertEqual(d.stepLabel, "1 of 3")
        XCTAssertTrue(d.isFirst)
        d.next()
        XCTAssertEqual(d.step, 0, "no answer yet: Next does nothing")
        d.toggle(0, 0); d.next()
        XCTAssertEqual(d.stepLabel, "2 of 3")
        d.toggle(1, 0); d.next(); d.setOther(2, "careful")
        XCTAssertTrue(d.isLast)
        d.back(); d.back()
        XCTAssertEqual(d.answer(0), "Postgres", "kept while moving back")
        XCTAssertTrue(d.isComplete)
        XCTAssertEqual(d.answers, ["Postgres", "lint", "careful"])
        d.back()
        XCTAssertEqual(d.step, 0, "never before the first")
    }

    func testIncompleteUntilEveryQuestionIsAnswered() {
        var d = AskDraft(questions: questions)
        d.toggle(0, 0); d.toggle(1, 0)
        XCTAssertFalse(d.isComplete)
        d.setOther(2, "   ")
        XCTAssertFalse(d.isComplete, "blank Other is no answer")
    }

    func testOtherAloneIsSubmittableOnACardWithOptions() {
        var d = AskDraft(questions: Array(questions.prefix(1)))
        XCTAssertFalse(d.isComplete)
        d.setOther(0, "SQLite")
        XCTAssertTrue(d.isComplete, "typing only in Other is an answer")
        XCTAssertEqual(d.answers, ["SQLite"])
    }

    func testOnlySeveralQuestionsUseTheOverlay() {
        XCTAssertTrue(AskDraft.usesOverlay(questions))
        XCTAssertFalse(AskDraft.usesOverlay(Array(questions.prefix(1))))
    }

    func testOutOfRangeIsIgnored() {
        var d = AskDraft(questions: questions)
        d.toggle(9, 0); d.toggle(0, 9); d.setOther(9, "x")
        XCTAssertEqual(d.answers, ["", "", ""])
    }
}
