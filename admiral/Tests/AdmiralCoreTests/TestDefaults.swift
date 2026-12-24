import XCTest

extension XCTestCase {
    /// A `UserDefaults` suite of this test's own, gone when the test ends.
    ///
    /// The suite is named by an absolute path in the temp folder, which `CFPreferences` takes as
    /// the plist's own location — so nothing lands in ~/Library/Preferences. A plain name did,
    /// one plist per suite, and `removePersistentDomain` does not help: cfprefsd writes the
    /// emptied domain back as an empty plist after the test, so thousands piled up there.
    func makeTestDefaults(_ prefix: String = "admiral-test") -> UserDefaults {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("admiral-test-defaults", isDirectory: true)
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let name = dir.appendingPathComponent("defaults").path
        guard let defaults = UserDefaults(suiteName: name) else { fatalError("no defaults suite at \(name)") }
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return defaults
    }
}
