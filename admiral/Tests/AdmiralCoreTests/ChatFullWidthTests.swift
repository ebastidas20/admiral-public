import XCTest
@testable import AdmiralCore

final class ChatFullWidthTests: XCTestCase {
    func testDefaultsOffAndAStoredValueWins() throws {
        let suite = "chatfullwidth-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        XCTAssertEqual(ChatFullWidth.key, "admiral.chat.fullWidth")
        XCTAssertFalse(ChatFullWidth.stored(in: defaults))
        defaults.set(true, forKey: ChatFullWidth.key)
        XCTAssertTrue(ChatFullWidth.stored(in: defaults))
    }
}
