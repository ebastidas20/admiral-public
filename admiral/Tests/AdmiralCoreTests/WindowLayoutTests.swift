import XCTest
@testable import AdmiralCore

final class WindowLayoutTests: XCTestCase {
    func testThePositionDefaultsLeftAndAStoredOneWins() throws {
        let suite = "windowlayout-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        XCTAssertEqual(SidebarPosition.stored(in: defaults), .left)
        defaults.set("right", forKey: SidebarPosition.key)
        XCTAssertEqual(SidebarPosition.stored(in: defaults), .right)
        defaults.set("sideways", forKey: SidebarPosition.key)
        XCTAssertEqual(SidebarPosition.stored(in: defaults), .left, "unknown is the default")
    }

    func testLeftIsTodaysOrder() {
        XCTAssertEqual(WindowLayout(.left).panes(activity: true, footprint: true),
                       [.sidebar, .detail, .activity, .footprint])
    }

    /// Right mirrors it: Footprint and Activity on the left, Activity still beside the detail.
    func testRightMirrorsTheWindow() {
        XCTAssertEqual(WindowLayout(.right).panes(activity: true, footprint: true),
                       [.footprint, .activity, .detail, .sidebar])
        XCTAssertEqual(WindowLayout(.right).panes(activity: false, footprint: true), [.footprint, .detail, .sidebar])
        XCTAssertEqual(WindowLayout(.right).panes(activity: false, footprint: false), [.detail, .sidebar])
    }

    /// The toolbar's ends toggle the panes at the window's ends.
    func testTheToolbarTogglesFollowTheEdges() {
        XCTAssertEqual(WindowLayout(.left).leadingToggle, .sidebar)
        XCTAssertEqual(WindowLayout(.left).trailingToggle, .footprint)
        XCTAssertEqual(WindowLayout(.right).leadingToggle, .footprint)
        XCTAssertEqual(WindowLayout(.right).trailingToggle, .sidebar)
    }

    func testEachPaneFacesItsSide() {
        let right = WindowLayout(.right)
        XCTAssertEqual(right.side(of: .sidebar), .right)
        XCTAssertEqual(right.side(of: .footprint), .left)
        XCTAssertEqual(right.side(of: .activity), .left)
        XCTAssertEqual(WindowLayout(.left).side(of: .footprint), .right)
    }
}
