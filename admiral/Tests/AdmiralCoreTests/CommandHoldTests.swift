import XCTest
@testable import AdmiralCore

/// Hold ⌘ alone for half a second and the sidebar's numbers show; anything else hides them.
final class CommandHoldTests: XCTestCase {
    private func start(_ hold: inout CommandHold) -> Int {
        guard case let .startTimer(generation) = hold.handle(.modifiers(commandAlone: true)) else {
            XCTFail("pressing ⌘ alone starts the timer"); return -1
        }
        return generation
    }

    func testHoldingCommandAloneShowsTheNumbersWhenTheTimerFires() {
        var hold = CommandHold()
        let generation = start(&hold)
        XCTAssertFalse(hold.showing, "not before the delay")
        XCTAssertEqual(hold.handle(.elapsed(generation: generation)), .none)
        XCTAssertTrue(hold.showing)
    }

    func testReleasingBeforeTheDelayShowsNothing() {
        var hold = CommandHold()
        let generation = start(&hold)
        _ = hold.handle(.modifiers(commandAlone: false))
        _ = hold.handle(.elapsed(generation: generation))
        XCTAssertFalse(hold.showing)
    }

    /// A timer left over from a quick tap must not show the numbers early in the next hold.
    func testAStaleTimerDoesNotFireIntoTheNextHold() {
        var hold = CommandHold()
        let first = start(&hold)
        _ = hold.handle(.modifiers(commandAlone: false))
        let second = start(&hold)
        XCTAssertNotEqual(first, second)
        _ = hold.handle(.elapsed(generation: first))
        XCTAssertFalse(hold.showing, "the first tap's timer is ignored")
        _ = hold.handle(.elapsed(generation: second))
        XCTAssertTrue(hold.showing)
    }

    /// ⌘2 (or any key), a click, ⌘⇧, or leaving the app hides them.
    func testAnyOtherInputHidesTheNumbers() {
        for cancel: CommandHold.Event in [.keyDown, .mouseDown, .modifiers(commandAlone: false), .deactivated] {
            var hold = CommandHold()
            _ = hold.handle(.elapsed(generation: start(&hold)))
            XCTAssertTrue(hold.showing)
            _ = hold.handle(cancel)
            XCTAssertFalse(hold.showing, "\(cancel)")
        }
    }

    /// After a key while ⌘ is still down, nothing comes back until ⌘ is pressed alone again.
    func testAKeyDuringTheHoldEndsItForGood() {
        var hold = CommandHold()
        let generation = start(&hold)
        _ = hold.handle(.keyDown)
        _ = hold.handle(.elapsed(generation: generation))
        XCTAssertFalse(hold.showing)
    }

    /// A second "⌘ alone" (Caps Lock toggled mid-hold) neither restarts the timer nor hides.
    func testARepeatedCommandAloneIsIgnored() {
        var hold = CommandHold()
        let generation = start(&hold)
        XCTAssertEqual(hold.handle(.modifiers(commandAlone: true)), .none)
        _ = hold.handle(.elapsed(generation: generation))
        XCTAssertTrue(hold.showing)
        XCTAssertEqual(hold.handle(.modifiers(commandAlone: true)), .none)
        XCTAssertTrue(hold.showing)
    }

    func testTheDelayIsHalfASecond() {
        XCTAssertEqual(CommandHold.delay, 0.5)
    }
}
