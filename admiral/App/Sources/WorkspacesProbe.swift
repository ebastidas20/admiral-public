import AppKit
import SwiftUI
import AdmiralCore

/// Settings → Workspaces and the New form's Workspace menu, drawn into PNGs from fixtures, dark
/// and light, as part of `-probeProfilesUI` (same isolation: `ADMIRAL_SUPPORT_DIR` for the list,
/// `-uiTestClaudeHome` for every folder and config written). The empty state first (no workspaces:
/// the pane says what to do, the form opens on Other folder), then five workspaces — one whose
/// folder is gone, two with open tabs — through the pane, the Add and Remove sheets, the form with
/// the menu open, and Other folder with the save offer. Then the store's checks, a workspace_*
/// tool changing the list the pane draws, and a tab commissioned in a trusted workspace under a
/// profile: that profile's `.claude.json` (fixture) marks it trusted, the default's does not.
extension AppModel {
    func drawWorkspaces(home: URL, dir: String, check: @escaping (String, Bool, String) -> Void) async {
        let store = self.workspaceStore
        let fm = FileManager.default
        func draw<V: View>(_ name: String, _ view: V, _ size: NSSize, dark: Bool) async {
            let file = name + (dark ? "" : "-light") + ".png"
            let ok = await self.renderOffscreen(view, size: size, dark: dark, to: dir + "/" + file)
            check("\(name) drawn\(dark ? "" : " (light)")", ok, file)
        }
        func pane(_ selected: UUID? = nil) -> some View {
            WorkspacesSettingsView(store: store, selected: selected).frame(width: 640).background(Theme.surface)
        }
        func form(folder: String? = nil, menuOpen: Bool = false) -> some View {
            NewTerminalForm(folder: folder, menuOpen: menuOpen).background(Theme.contentBackground)
        }

        // Empty: nothing saved yet.
        for w in store.workspaces { store.remove(w.id) }
        self.newSessionMode = .claudeCode
        for dark in [true, false] {
            await draw("workspaces-empty", pane(), NSSize(width: 640, height: 300), dark: dark)
            await draw("new-form-workspaces-empty", form(), NSSize(width: 460, height: 520), dark: dark)
        }
        check("no workspaces: the form starts on Other folder", store.startingWorkspace == nil, "startingWorkspace=nil")

        // Five workspaces under the fixture home; old-spike's folder is gone.
        let root = home.deletingLastPathComponent().appendingPathComponent("pp")
        let folders = [("admiral", "harbor"), ("agents", "agents"),
                       ("billing", "workbench/modules/billing"),
                       ("hie", "hie-service"), ("old-spike", "old-spike")]
        var ids: [String: UUID] = [:]
        for (name, path) in folders {
            let url = root.appendingPathComponent(path)
            try? fm.createDirectory(at: url, withIntermediateDirectories: true)
            if case let .success(w) = store.add(folder: url.path, name: name) { ids[name] = w.id }
        }
        try? fm.removeItem(at: root.appendingPathComponent("old-spike"))
        check("five workspaces saved", store.workspaces.map(\.name)
              == ["admiral", "agents", "billing", "hie", "old-spike"], store.workspaces.map(\.name).joined(separator: ","))
        check("a missing folder reads as not found", store.workspace(named: "old-spike")?.exists == false, "old-spike")
        store.markUsed(ids["admiral"])

        // Open tabs for the counts: asleep fixtures (no process), three in admiral, one in hie.
        var fixtureTabs: [UUID] = []
        for (i, path) in ["harbor", "harbor", "harbor/admiral", "hie-service"].enumerated() {
            let record = OpenSessionRecord(cwd: root.appendingPathComponent(path).path,
                                           sessionID: UUID().uuidString.lowercased(), callsign: "ws-tab-\(i)")
            fixtureTabs.append(self.sessions.restoreAsleep(record, agentType: .claudeCode).id)
        }
        let admiral = store.workspace(named: "admiral")!
        check("open tabs counted in and below the folder",
              admiral.openTabCount(self.sessions.sessions.map(\.cwd)) == 3, "admiral: 3 tabs")

        let devbox = root.appendingPathComponent("workbench")
        let spike = home.deletingLastPathComponent().appendingPathComponent("code/spike-auth")
        try? fm.createDirectory(at: spike, withIntermediateDirectories: true)
        // Another folder named hie: Other folder can't save it under a name that is taken.
        let otherHie = home.deletingLastPathComponent().appendingPathComponent("code/hie")
        try? fm.createDirectory(at: otherHie, withIntermediateDirectories: true)
        for dark in [true, false] {
            await draw("workspaces-settings", SettingsWindow(section: .workspaces), NSSize(width: 860, height: 600), dark: dark)
            await draw("workspaces-selected", pane(ids["admiral"]), NSSize(width: 640, height: 560), dark: dark)
            await draw("workspaces-missing-selected", pane(ids["old-spike"]), NSSize(width: 640, height: 600), dark: dark)
            await draw("workspace-add-sheet", AddWorkspaceSheet(store: store, folder: devbox.path),
                       NSSize(width: 440, height: 350), dark: dark)
            await draw("workspace-add-sheet-taken", AddWorkspaceSheet(store: store, folder: devbox.path, name: "hie"),
                       NSSize(width: 440, height: 350), dark: dark)
            await draw("workspace-add-sheet-empty", AddWorkspaceSheet(store: store), NSSize(width: 440, height: 350), dark: dark)
            let spikeWorkspace = store.workspace(named: "old-spike")!
            await draw("workspace-remove-confirm", ConfirmDeleteSheet(
                title: "Remove \u{201C}\(spikeWorkspace.name)\u{201D}?",
                message: "New Session stops offering it. The folder \(spikeWorkspace.folder) and any tabs open in it "
                    + "are not touched. You can add it again at any time.",
                confirmLabel: "Remove Workspace", onConfirm: {}), NSSize(width: 380, height: 170), dark: dark)
            await draw("new-form-workspace", form(), NSSize(width: 460, height: 520), dark: dark)
            await draw("new-form-workspace-menu", form(menuOpen: true), NSSize(width: 460, height: 640), dark: dark)
            await draw("new-form-other-folder", form(folder: spike.path), NSSize(width: 460, height: 560), dark: dark)
            await draw("new-form-other-folder-name-taken", form(folder: otherHie.path),
                       NSSize(width: 460, height: 560), dark: dark)
            self.newSessionMode = .bash
            await draw("new-bash-workspace", form(), NSSize(width: 460, height: 420), dark: dark)
            self.newSessionMode = .claudeCode
        }

        // The checks the sheet and the pane show, from the store they ask.
        check("a taken name is refused, in any case", store.nameProblem("HIE") == .nameTaken("hie"),
              store.nameProblem("HIE")?.inlineMessage ?? "allowed")
        check("a missing folder is refused", WorkspaceStore.folderProblem(spike.path + "-nope") != nil,
              WorkspaceStore.folderProblem(spike.path + "-nope")?.description ?? "allowed")
        check("the last-used workspace starts the form", store.startingWorkspace?.name == "admiral",
              store.startingWorkspace?.name ?? "none")

        // A workspace_* tool changes what Settings draws.
        let added = self.bridge.addWorkspace(folder: spike.path, name: nil, trusted: false)
        check("workspace_add answers as designed", added.ok && added.message.hasPrefix("Added spike-auth \u{2192} "),
              added.message)
        check("the pane's store has it at once", store.workspace(named: "spike-auth")?.trusted == false, "spike-auth")
        for dark in [true, false] {
            await draw("workspaces-after-mcp-add", pane(store.workspace(named: "spike-auth")?.id),
                       NSSize(width: 640, height: 620), dark: dark)
        }
        let listed = self.bridge.listWorkspaces().message
        check("workspace_list lists every one", listed.contains("\"name\": \"spike-auth\"")
              && listed.contains("\"exists\": false"), listed.replacingOccurrences(of: "\n", with: " "))
        let removed = self.bridge.removeWorkspace(named: "spike-auth")
        check("workspace_remove answers as designed", removed.message == "Removed spike-auth", removed.message)
        let unknown = self.bridge.removeWorkspace(named: "hie2")
        check("an unknown name lists the workspaces", unknown.message
              == "No workspace named hie2. Workspaces: admiral, agents, billing, hie, old-spike.", unknown.message)

        // Trust through the real commission: a tab under `personal` in the trusted admiral
        // workspace marks it in personal's own .claude.json (the fixture's), not the default's.
        let personalConfig = ClaudeProfiles.globalConfigURL(slug: "personal", defaultHome: home)
        let defaultConfig = ClaudeProfiles.globalConfigURL(slug: nil, defaultHome: home)
        let before = Set(self.sessions.sessions.map(\.id))
        self.newSession(name: "probe-ws", cwd: admiral.expandedFolder, claudeProfile: "personal")
        let made = self.sessions.sessions.first { !before.contains($0.id) }
        func trusted(_ config: URL, _ cwd: String) -> Bool {
            guard let data = try? Data(contentsOf: config),
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let entry = (json["projects"] as? [String: Any])?[cwd] as? [String: Any] else { return false }
            return entry["hasTrustDialogAccepted"] as? Bool == true
        }
        check("a trusted workspace's tab is trusted under its profile", made != nil
              && trusted(personalConfig, admiral.expandedFolder), personalConfig.path)
        check("…and never in the default profile's config", !trusted(defaultConfig, admiral.expandedFolder),
              defaultConfig.path)
        if let made { self.sessions.delete(made.id) }
        store.update(ids["hie"]!, trusted: false)
        let hie = store.workspace(named: "hie")!
        self.newSession(name: "probe-ws-hie", cwd: hie.expandedFolder, claudeProfile: "personal")
        let hieTab = self.sessions.sessions.first { $0.customName == "probe-ws-hie" || $0.callsign == "probe-ws-hie" }
        check("an untrusted workspace's tab writes nothing", !trusted(personalConfig, hie.expandedFolder),
              personalConfig.path)
        if let hieTab { self.sessions.delete(hieTab.id) }
        for id in fixtureTabs { self.sessions.delete(id) }
    }
}
