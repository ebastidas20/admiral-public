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
        XCTAssertEqual(WindowLayout(.left).panes(footprint: true), [.sidebar, .detail, .footprint])
        XCTAssertEqual(WindowLayout(.left).panes(footprint: false), [.sidebar, .detail])
    }

    /// Right mirrors it: Footprint on the left.
    func testRightMirrorsTheWindow() {
        XCTAssertEqual(WindowLayout(.right).panes(footprint: true), [.footprint, .detail, .sidebar])
        XCTAssertEqual(WindowLayout(.right).panes(footprint: false), [.detail, .sidebar])
    }

    /// Activity sits between the detail and Footprint, on Footprint's side, in both positions.
    func testActivitySitsBesideTheDetailOnFootprintsSide() {
        XCTAssertEqual(WindowLayout(.left).panes(footprint: true, activity: true),
                       [.sidebar, .detail, .activity, .footprint])
        XCTAssertEqual(WindowLayout(.right).panes(footprint: false, activity: true), [.activity, .detail, .sidebar])
        XCTAssertEqual(WindowLayout(.right).side(of: .activity), .left)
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
        XCTAssertEqual(WindowLayout(.left).side(of: .footprint), .right)
    }
}
