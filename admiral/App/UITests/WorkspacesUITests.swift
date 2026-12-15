import XCTest

/// Settings → Workspaces and the New form's Workspace menu, driven on the real window: add
/// through the sheet, rename and untrust as you type, remove behind the confirm; the empty New
/// form on Other folder saving a workspace on Create, the next form starting on it; the menu
/// picking a workspace, refusing a missing one, Other folder…, ⌘O, Esc, Manage Workspaces….
/// Isolated: its own support dir (the list), Claude home, and `/bin/cat` for any tab opened.
final class WorkspacesUITests: XCTestCase {
    private var support: URL!
    private var app: XCUIApplication!

    override func setUpWithError() throws {
        continueAfterFailure = false
        app = XCUIApplication.isolated()
        support = URL(fileURLWithPath: try XCTUnwrap(app.launchEnvironment["ADMIRAL_SUPPORT_DIR"]))
        try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        app.launchArguments += ["-uiTest", "1", "-uiTestClaudeHome", support.appendingPathComponent("home/.claude").path,
                                "-uiTestExecutable", "/bin/cat"]
    }

    override func tearDownWithError() throws {
        app?.terminate()
        if let support { try? FileManager.default.removeItem(at: support) }
    }

    private func folder(_ name: String) throws -> String {
        let url = support.appendingPathComponent("folders/\(name)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url.path
    }

    /// Writes workspaces.json before launch: `(name, folder)` pairs, `lastUsed` an index.
    private func seed(_ workspaces: [(String, String)], lastUsed: Int? = nil) throws {
        let ids = workspaces.map { _ in UUID().uuidString }
        let rows = zip(ids, workspaces).map { id, w in
            "{\"id\":\"\(id)\",\"name\":\"\(w.0)\",\"folder\":\"\(w.1)\",\"trusted\":true}"
        }
        let last = lastUsed.map { ",\"lastUsed\":\"\(ids[$0])\"" } ?? ""
        try Data("{\"workspaces\":[\(rows.joined(separator: ","))]\(last)}".utf8)
            .write(to: support.appendingPathComponent("workspaces.json"))
    }

    private func stored() throws -> [String: Any] {
        let data = try Data(contentsOf: support.appendingPathComponent("workspaces.json"))
        return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    private func storedList() throws -> [[String: Any]] {
        try XCTUnwrap(try stored()["workspaces"] as? [[String: Any]])
    }

    private func element(_ id: String) -> XCUIElement { app.descendants(matching: .any)[id].firstMatch }

    private func launch() {
        app.launch()
        _ = app.wait(for: .runningForeground, timeout: 10)
    }

    /// Clicks `open` until `appears` shows (a click on a window that isn't key only focuses it).
    private func click(_ open: XCUIElement, until appears: XCUIElement) {
        XCTAssertTrue(open.waitForExistence(timeout: 20), "\(open) should exist")
        for _ in 0..<4 where !appears.exists {
            app.activate()
            open.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).click()
            _ = appears.waitForExistence(timeout: 3)
        }
        XCTAssertTrue(appears.waitForExistence(timeout: 5), "\(appears) should appear")
    }

    private func replaceText(_ field: XCUIElement, with text: String) {
        XCTAssertTrue(field.waitForExistence(timeout: 5), "\(field) should exist")
        field.click()
        field.typeKey("a", modifierFlags: .command)
        field.typeText(text)
    }

    /// Waits until `condition` holds on what is stored (saving happens as you type).
    private func waitForStore(_ what: String, _ condition: @escaping () -> Bool) {
        let done = expectation(for: NSPredicate { _, _ in condition() }, evaluatedWith: nil)
        done.expectationDescription = what
        wait(for: [done], timeout: 5)
    }

    func testAddRenameUntrustAndRemoveInSettings() throws {
        let path = try folder("workbench")
        launch()
        click(app.buttons["settings-open"], until: element("settings-section-Workspaces"))
        element("settings-section-Workspaces").coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).click()
        XCTAssertTrue(element("workspaces-empty").waitForExistence(timeout: 5), "the empty state shows")

        click(element("workspaces-add"), until: element("workspace-add-folder"))
        replaceText(element("workspace-add-folder"), with: path)
        XCTAssertEqual(element("workspace-add-name").value as? String, "workbench", "the name follows the folder")
        element("workspace-add-confirm").click()
        XCTAssertTrue(element("workspaces-row-workbench").waitForExistence(timeout: 5), "the new row is listed")
        XCTAssertEqual(try storedList().first?["name"] as? String, "workbench")
        XCTAssertEqual(try storedList().first?["trusted"] as? Bool, true, "trusted by default")

        replaceText(element("workspace-name"), with: "devbox")
        XCTAssertTrue(element("workspaces-row-devbox").waitForExistence(timeout: 5), "the row follows the name as typed")
        waitForStore("renamed without Return") { (try? self.storedList().first?["name"] as? String) == "devbox" }

        element("workspace-trusted").click()
        waitForStore("untrusted") { (try? self.storedList().first?["trusted"] as? Bool) == false }

        element("workspaces-remove").click()
        XCTAssertTrue(element("confirm-delete").waitForExistence(timeout: 5), "removing asks first")
        element("confirm-delete").click()
        XCTAssertTrue(element("workspaces-row-devbox").waitForNonExistence(timeout: 5), "the row is gone")
        XCTAssertTrue(try storedList().isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: path), "the folder itself stays")
    }

    func testOtherFolderSavesAWorkspaceOnCreateAndTheNextFormStartsOnIt() throws {
        let path = try folder("spike-auth")
        launch()
        let field = element("new-session-workspace")
        click(app.buttons["new-bash-button"], until: field)
        XCTAssertEqual(field.value as? String, "Other folder", "no workspaces saved: the form opens on Other folder")
        XCTAssertTrue(element("new-session-folder-hint").exists, "and says what to do")
        replaceText(element("new-session-name"), with: "spike")
        replaceText(element("new-session-folder"), with: path)
        let save = element("new-session-save-workspace")
        XCTAssertTrue(save.waitForExistence(timeout: 5), "a typed folder is offered as a workspace")
        XCTAssertEqual(save.value as? Int, 1, "ticked by default")
        element("new-session-create").click()

        XCTAssertTrue(field.waitForNonExistence(timeout: 5), "the form closes")
        XCTAssertEqual(try storedList().first?["name"] as? String, "spike-auth", "saved on Create")
        XCTAssertNotNil(try stored()["lastUsed"], "remembered as last used")

        click(app.buttons["new-bash-button"], until: field)
        XCTAssertEqual(field.value as? String, "spike-auth", "the next form starts on the last-used workspace")
    }

    func testMenuPicksAWorkspaceOtherFolderAndManage() throws {
        try seed([("admiral", try folder("harbor")), ("hie", try folder("hie-service")),
                  ("old-spike", support.appendingPathComponent("gone").path)], lastUsed: 0)
        launch()
        let field = element("new-session-workspace")
        let menu = element("new-session-workspace-menu")
        click(app.buttons["new-bash-button"], until: field)
        XCTAssertEqual(field.value as? String, "admiral", "starts on the last-used workspace")

        click(field, until: menu)
        XCTAssertFalse(element("new-session-workspace-item-old-spike").isEnabled, "a missing folder can't be picked")
        element("new-session-workspace-item-hie").click()
        XCTAssertTrue(menu.waitForNonExistence(timeout: 5), "picking closes the menu")
        XCTAssertEqual(field.value as? String, "hie")

        app.typeKey("o", modifierFlags: .command)
        XCTAssertTrue(element("new-session-folder").waitForExistence(timeout: 5), "⌘O shows the path field")
        XCTAssertEqual(field.value as? String, "Other folder")

        click(field, until: menu)
        element("new-session-workspace-item-admiral").click()
        XCTAssertEqual(field.value as? String, "admiral")
        click(field, until: element("new-session-other-folder"))
        element("new-session-other-folder").click()
        XCTAssertTrue(element("new-session-folder").waitForExistence(timeout: 5), "Other folder… shows the path field")
        XCTAssertEqual(field.value as? String, "Other folder")

        click(field, until: menu)
        app.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(menu.waitForNonExistence(timeout: 5), "Esc closes the menu")
        XCTAssertTrue(field.exists, "…and leaves the form open")

        click(field, until: element("new-session-manage-workspaces"))
        element("new-session-manage-workspaces").click()
        XCTAssertTrue(element("workspaces-row-admiral").waitForExistence(timeout: 10),
                      "Manage Workspaces… opens Settings on Workspaces")
    }
}
