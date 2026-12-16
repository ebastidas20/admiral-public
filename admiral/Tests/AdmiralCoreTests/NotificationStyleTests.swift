import XCTest
@testable import AdmiralCore

final class NotificationStyleTests: XCTestCase {
    private var defaults: UserDefaults!
    private var suite: String!

    override func setUp() {
        suite = "notif-style-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suite)
    }
    override func tearDown() { defaults.removePersistentDomain(forName: suite) }

    func testBothUntilChosenOtherwise() {
        XCTAssertEqual(NotificationStyle.current(defaults: defaults), .both)
        defaults.set("nonsense", forKey: NotificationStyle.key)
        XCTAssertEqual(NotificationStyle.current(defaults: defaults), .both)
        defaults.set("badge", forKey: NotificationStyle.key)
        XCTAssertEqual(NotificationStyle.current(defaults: defaults), .badge)
    }

    func testChannels() {
        XCTAssertEqual(NotificationStyle.banners.showsBanners, true)
        XCTAssertEqual(NotificationStyle.banners.showsBadge, false)
        XCTAssertEqual(NotificationStyle.badge.showsBanners, false)
        XCTAssertEqual(NotificationStyle.badge.showsBadge, true)
        XCTAssertEqual(NotificationStyle.both.showsBanners, true)
        XCTAssertEqual(NotificationStyle.both.showsBadge, true)
    }

    func testBadgeShownNeedsTheMasterSwitchAndABadgeStyle() {
        XCTAssertTrue(NotificationStyle.badgeShown(defaults: defaults))
        defaults.set("banners", forKey: NotificationStyle.key)
        XCTAssertFalse(NotificationStyle.badgeShown(defaults: defaults))
        defaults.set("badge", forKey: NotificationStyle.key)
        XCTAssertTrue(NotificationStyle.badgeShown(defaults: defaults))
        defaults.set(false, forKey: NotificationPolicy.masterKey)
        XCTAssertFalse(NotificationStyle.badgeShown(defaults: defaults))
    }

    func testKeyName() { XCTAssertEqual(NotificationStyle.key, "admiral.notify.style") }
}
