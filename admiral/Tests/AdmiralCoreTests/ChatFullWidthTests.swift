import XCTest
@testable import AdmiralCore

final class ChatFullWidthTests: XCTestCase {
    func testDefaultsOffAndAStoredValueWins() throws {
        let defaults = makeTestDefaults("chatfullwidth")
        XCTAssertEqual(ChatFullWidth.key, "admiral.chat.fullWidth")
        XCTAssertFalse(ChatFullWidth.stored(in: defaults))
        defaults.set(true, forKey: ChatFullWidth.key)
        XCTAssertTrue(ChatFullWidth.stored(in: defaults))
    }
}
