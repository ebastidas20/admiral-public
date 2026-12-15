import XCTest

/// Settings → Profiles saves what you type and pick, with nothing else done: no Return, no click
/// away. The description is typed, the sheet closed with Close; the color is picked, the sheet
/// closed with Esc. Each time the file on disk holds it and the reopened sheet shows it.
/// Isolated: its own support dir (the profile list) and Claude home (no real accounts read).
final class ProfilesSettingsUITests: XCTestCase {
    private var support: URL!
    private var app: XCUIApplication!

    override func setUpWithError() throws {
        continueAfterFailure = false
        app = XCUIApplication.isolated()
        support = URL(fileURLWithPath: try XCTUnwrap(app.launchEnvironment["ADMIRAL_SUPPORT_DIR"]))
        try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        try Data(#"[{"slug":"client-work","restrictsFolders":true,"allowedFolders":["/w"],"description":"","isFallback":false}]"#.utf8)
            .write(to: support.appendingPathComponent("claude-profiles.json"))
        app.launchArguments += ["-uiTest", "1", "-uiTestClaudeHome", support.appendingPathComponent("home/.claude").path]
        app.launch()
        _ = app.wait(for: .runningForeground, timeout: 10)
    }

    override func tearDownWithError() throws {
        app?.terminate()
        if let support { try? FileManager.default.removeItem(at: support) }
    }

    private func stored() throws -> [String: Any] {
        let data = try Data(contentsOf: support.appendingPathComponent("claude-profiles.json"))
        let list = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [[String: Any]])
        return try XCTUnwrap(list.first { $0["slug"] as? String == "client-work" })
    }

    private func element(_ id: String) -> XCUIElement { app.descendants(matching: .any)[id].firstMatch }

    /// Opens Settings on Profiles with client-work selected.
    private func openProfile() {
        let open = app.buttons["settings-open"]
        XCTAssertTrue(open.waitForExistence(timeout: 20), "Settings sidebar row should exist")
        let rail = element("settings-section-Profiles")
        for _ in 0..<4 where !rail.exists {
            app.activate()
            open.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).click()
            _ = rail.waitForExistence(timeout: 3)
        }
        XCTAssertTrue(rail.waitForExistence(timeout: 5), "settings sheet should be open")
        rail.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).click()
        let row = element("profiles-row-client-work")
        XCTAssertTrue(row.waitForExistence(timeout: 5), "the client-work row should be listed")
        row.click()
        XCTAssertTrue(element("profile-description").waitForExistence(timeout: 5))
    }

    private func close(_ how: String) {
        if how == "esc" { app.typeKey(.escape, modifierFlags: []) } else { element("settings-close").click() }
        XCTAssertTrue(element("settings-section-Profiles").waitForNonExistence(timeout: 5), "settings should close")
    }

    func testDescriptionSavesWithoutReturnAndSurvivesClose() throws {
        let text = "Client work: billing repos and monthly reports. Not for side projects."
        openProfile()
        let field = element("profile-description")
        field.click()
        field.typeText(text)
        close("button")   // no Return, no click elsewhere

        XCTAssertEqual(try stored()["description"] as? String, text, "the file holds what was typed")
        openProfile()
        XCTAssertEqual(element("profile-description").value as? String, text, "the reopened sheet shows it")
    }

    func testColorPickSavesAndSurvivesClose() throws {
        openProfile()
        let red = element("profile-color-E5484D")
        XCTAssertTrue(red.waitForExistence(timeout: 5), "the swatches should show")
        XCTAssertTrue(element("profile-color-custom").exists, "the custom color well should show")
        red.click()
        close("esc")

        XCTAssertEqual(try stored()["colorHex"] as? String, "#E5484D", "the file holds the pick")
        XCTAssertEqual(try stored()["allowedFolders"] as? [String], ["/w"], "the folder rule is untouched")
        openProfile()
        element("profile-color-2F6BFF").click()
        close("button")
        XCTAssertEqual(try stored()["colorHex"] as? String, "#2F6BFF", "a second pick replaces the first")

        // Any other color: the custom swatch opens the system color panel.
        openProfile()
        element("profile-color-custom").click()
        XCTAssertTrue(app.windows["Colors"].waitForExistence(timeout: 5), "the color panel should open")
    }
}
