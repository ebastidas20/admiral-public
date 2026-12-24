import XCTest
@testable import AdmiralCore

final class WatchdogStateStoreTests: XCTestCase {
    private var defaults: UserDefaults!
    private let suite = "wd-store-tests"

    override func setUp() {
        super.setUp()
        defaults = UserDefaults(suiteName: suite)
        defaults.removePersistentDomain(forName: suite)
    }

    func testRoundTripAndRemove() {
        let store = WatchdogStateStore(defaults: defaults)
        XCTAssertNil(store.state(forSession: "sid1"))

        var s = WatchdogState()
        s.phase = .armed
        s.trigger = "/drive-ticket to PROD"
        store.set(s, forSession: "sid1")
        XCTAssertEqual(store.state(forSession: "sid1"), s)
        // A second instance (fresh load) sees the same state — persistence, not cache.
        XCTAssertEqual(WatchdogStateStore(defaults: defaults).state(forSession: "sid1"), s)

        store.set(nil, forSession: "sid1")
        XCTAssertNil(store.state(forSession: "sid1"))
    }

    /// The sidebar asks for every tab's state on every redraw: the store decodes its defaults once
    /// and answers from memory after, writes included.
    func testReadsComeFromMemoryAfterTheFirst() {
        let store = WatchdogStateStore(defaults: defaults)
        var s = WatchdogState()
        s.phase = .armed
        store.set(s, forSession: "sid1")
        for _ in 0..<50 { _ = store.state(forSession: "sid1"); _ = store.state(forSession: "other") }
        XCTAssertEqual(store.decodes, 1, "decoded once, for the first write")
        XCTAssertEqual(store.state(forSession: "sid1"), s)
    }

    /// Two Admirals on one profile share these defaults: a store that answered from memory must
    /// see the other's write, and its own write must keep it.
    func testAnotherWritersChangesAreReadAndKept() {
        let mine = WatchdogStateStore(defaults: defaults)
        let theirs = WatchdogStateStore(defaults: defaults)
        mine.set(WatchdogState(phase: .armed), forSession: "a")
        XCTAssertNil(theirs.state(forSession: "b"))        // theirs has read (and kept) the map
        theirs.set(WatchdogState(phase: .probing), forSession: "b")
        XCTAssertEqual(mine.state(forSession: "b")?.phase, .probing, "their write is read")
        mine.set(WatchdogState(phase: .probing), forSession: "a")
        XCTAssertEqual(theirs.state(forSession: "b")?.phase, .probing, "my write kept theirs")
        XCTAssertEqual(WatchdogStateStore(defaults: defaults).state(forSession: "a")?.phase, .probing)
    }

    func testSessionsAreIndependent() {
        let store = WatchdogStateStore(defaults: defaults)
        store.set(WatchdogState(phase: .armed), forSession: "a")
        store.set(WatchdogState(phase: .probing), forSession: "b")
        XCTAssertEqual(store.state(forSession: "a")?.phase, .armed)
        XCTAssertEqual(store.state(forSession: "b")?.phase, .probing)
    }
}
