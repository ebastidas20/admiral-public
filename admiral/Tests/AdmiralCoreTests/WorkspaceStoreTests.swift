import XCTest
@testable import AdmiralCore

/// Settings → Workspaces: the store on disk, its checks, and last-used memory. Every folder is
/// under a temp dir this test makes and deletes.
@MainActor
final class WorkspaceStoreTests: XCTestCase {
    private var root: URL!
    private var support: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("workspaces-\(UUID().uuidString)")
        support = root.appendingPathComponent("support")
        try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
    }

    override func tearDown() {
        if let root { try? FileManager.default.removeItem(at: root) }
    }

    private func folder(_ name: String) throws -> String {
        let url = root.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url.path
    }

    func testAddSavesAndAFreshStoreReadsItBack() throws {
        let hie = try folder("hie-service")
        let store = WorkspaceStore(supportDir: support)
        let added = try store.add(folder: hie + "/", name: "hie", trusted: false).get()
        XCTAssertEqual(added.name, "hie")
        XCTAssertEqual(added.folder, hie, "trailing slash dropped")
        XCTAssertFalse(added.trusted)
        store.markUsed(added.id)

        let reread = WorkspaceStore(supportDir: support)
        XCTAssertEqual(reread.workspaces, [added])
        XCTAssertEqual(reread.lastUsedID, added.id)
        XCTAssertEqual(store.url.lastPathComponent, "workspaces.json")
        let mode = try FileManager.default.attributesOfItem(atPath: store.url.path)[.posixPermissions] as? Int
        XCTAssertEqual(mode, 0o600)
    }

    func testNameDefaultsToTheFolderAndTrustDefaultsOn() throws {
        let store = WorkspaceStore(supportDir: support)
        let w = try store.add(folder: try folder("workbench"), name: "  ").get()
        XCTAssertEqual(w.name, "workbench")
        XCTAssertTrue(w.trusted)
        XCTAssertEqual(SavedWorkspace.defaultName(for: "~/pp/harbor/"), "harbor")
        XCTAssertEqual(SavedWorkspace.defaultName(for: "/"), "")
    }

    func testFolderIsStoredWithTildeAndComparedExpanded() {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        XCTAssertEqual(SavedWorkspace.abbreviated(home + "/pp/harbor/"), "~/pp/harbor")
        let w = SavedWorkspace(name: "admiral", folder: home + "/pp/harbor")
        XCTAssertEqual(w.folder, "~/pp/harbor")
        XCTAssertEqual(w.expandedFolder, home + "/pp/harbor")
        XCTAssertTrue(w.isFolder(of: home + "/pp/harbor/"))
        XCTAssertTrue(w.isFolder(of: "~/pp/harbor"))
        XCTAssertFalse(w.isFolder(of: home + "/pp/harbor-other"))
        XCTAssertFalse(w.isFolder(of: home + "/pp/harbor/admiral"), "exactly the folder, not below it")
        XCTAssertTrue(w.contains(cwd: home + "/pp/harbor/admiral"), "a tab below it counts as in it")
        XCTAssertFalse(w.contains(cwd: home + "/pp/harbor-other"))
    }

    func testDuplicateNameIsRefusedCaseInsensitively() throws {
        let store = WorkspaceStore(supportDir: support)
        try store.add(folder: try folder("a"), name: "hie").get()
        XCTAssertEqual(store.add(folder: try folder("b"), name: "HIE"), .failure(.nameTaken("hie")))
        XCTAssertEqual(store.workspaces.count, 1)
        XCTAssertEqual(WorkspaceError.nameTaken("hie").description, "A workspace named hie already exists.")
        XCTAssertEqual(WorkspaceError.nameTaken("hie").inlineMessage, "\u{201C}hie\u{201D} is taken. Pick another name.")
    }

    func testANonFolderIsRefused() throws {
        let store = WorkspaceStore(supportDir: support)
        let file = root.appendingPathComponent("notes.txt")
        try Data("x".utf8).write(to: file)
        XCTAssertEqual(store.add(folder: file.path), .failure(.notAFolder(file.path)))
        XCTAssertEqual(store.add(folder: root.appendingPathComponent("missing").path),
                       .failure(.notAFolder(root.appendingPathComponent("missing").path)))
        XCTAssertEqual(store.add(folder: "relative/path"), .failure(.notAFolder("relative/path")))
        XCTAssertEqual(store.add(folder: "  "), .failure(.notAFolder("(empty)")))
        XCTAssertTrue(store.workspaces.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.url.path), "nothing written")
        XCTAssertEqual(WorkspaceError.notAFolder("~/code/x").description, "Not a folder: ~/code/x")
    }

    func testRenameRepointAndTrustChange() throws {
        let store = WorkspaceStore(supportDir: support)
        let hie = try store.add(folder: try folder("hie")).get()
        let other = try store.add(folder: try folder("other")).get()
        let moved = try folder("hie-svc")

        XCTAssertEqual(store.update(hie.id, name: "other"), .failure(.nameTaken("other")))
        XCTAssertEqual(store.update(hie.id, name: " "), .failure(.nameRequired))
        XCTAssertEqual(store.update(hie.id, folder: root.appendingPathComponent("gone").path),
                       .failure(.notAFolder(root.appendingPathComponent("gone").path)))
        XCTAssertEqual(try store.update(hie.id, name: "HIE").get().name, "HIE", "its own name in another case is fine")

        let updated = try store.update(hie.id, name: "hie-svc", folder: moved, trusted: false).get()
        XCTAssertEqual(updated.id, hie.id)
        XCTAssertEqual(updated.name, "hie-svc")
        XCTAssertEqual(updated.folder, moved)
        XCTAssertFalse(updated.trusted)
        XCTAssertEqual(WorkspaceStore(supportDir: support).workspaces, [updated, other])
    }

    func testRemoveForgetsItAndItsLastUse() throws {
        let store = WorkspaceStore(supportDir: support)
        let a = try store.add(folder: try folder("a")).get()
        let b = try store.add(folder: try folder("b")).get()
        store.markUsed(a.id)
        store.remove(a.id)
        XCTAssertEqual(store.workspaces, [b])
        XCTAssertNil(store.lastUsedID)
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent("a").path),
                      "the folder itself is not touched")
        XCTAssertEqual(WorkspaceStore(supportDir: support).workspaces, [b])
    }

    func testMoveTakesTheTargetsPlaceEitherWay() throws {
        let store = WorkspaceStore(supportDir: support)
        let ids = try ["a", "b", "c", "d"].map { try store.add(folder: try folder($0)).get().id }
        store.move(ids[0], to: ids[2])
        XCTAssertEqual(store.workspaces.map(\.name), ["b", "c", "a", "d"])
        store.move(ids[3], to: ids[1])
        XCTAssertEqual(store.workspaces.map(\.name), ["d", "b", "c", "a"])
        XCTAssertEqual(WorkspaceStore(supportDir: support).workspaces.map(\.name), ["d", "b", "c", "a"])
    }

    func testStartingWorkspaceSkipsAMissingFolder() throws {
        let store = WorkspaceStore(supportDir: support)
        XCTAssertNil(store.startingWorkspace, "none saved: the form starts on Other folder")
        let a = try store.add(folder: try folder("a")).get()
        let b = try store.add(folder: try folder("b")).get()
        XCTAssertEqual(store.startingWorkspace?.id, a.id, "nothing used yet: the first")
        store.markUsed(b.id)
        XCTAssertEqual(store.startingWorkspace?.id, b.id, "the last used")
        try FileManager.default.removeItem(atPath: b.expandedFolder)
        XCTAssertFalse(store.workspace(b.id)!.exists)
        XCTAssertEqual(store.startingWorkspace?.id, a.id, "last used is gone from disk: the first that exists")
        try FileManager.default.removeItem(atPath: a.expandedFolder)
        XCTAssertNil(store.startingWorkspace)
    }

    func testTabCountText() throws {
        let w = SavedWorkspace(name: "a", folder: try folder("a"))
        XCTAssertEqual(w.openTabCount([w.expandedFolder, w.expandedFolder + "/sub", root.path, "/elsewhere"]), 2)
        XCTAssertEqual(SavedWorkspace.tabCountText(0), "")
        XCTAssertEqual(SavedWorkspace.tabCountText(1), "1 tab")
        XCTAssertEqual(SavedWorkspace.tabCountText(3), "3 tabs")
    }

    func testAHandEditedFileWithoutTrustOrIdLoadsTrusted() throws {
        let a = try folder("a")
        try Data(#"{"workspaces":[{"name":"a","folder":"\#(a)"}],"lastUsed":"\#(UUID().uuidString)"}"#.utf8)
            .write(to: support.appendingPathComponent("workspaces.json"))
        let store = WorkspaceStore(supportDir: support)
        XCTAssertEqual(store.workspaces.map(\.name), ["a"])
        XCTAssertEqual(store.workspaces.first?.trusted, true)
        XCTAssertNil(store.lastUsedID, "a last-used id naming no workspace is dropped")
    }
}

/// The trust rule: a claude tab opened in a trusted workspace's folder is marked trusted in the
/// `.claude.json` of the profile it runs under, before spawn. Everything else writes nothing.
@MainActor
final class WorkspaceTrustTests: XCTestCase {
    private var root: URL!
    private var claudeHome: URL!
    private var store: WorkspaceStore!
    private var cwd: String!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("workspace-trust-\(UUID().uuidString)")
        claudeHome = root.appendingPathComponent(".claude")
        cwd = root.appendingPathComponent("repo").path
        try FileManager.default.createDirectory(atPath: cwd, withIntermediateDirectories: true)
        store = WorkspaceStore(supportDir: root.appendingPathComponent("support"))
    }

    override func tearDown() {
        if let root { try? FileManager.default.removeItem(at: root) }
    }

    private func manager(_ host: TerminalHost) -> SessionManager {
        let m = SessionManager(host: host, claudeHome: claudeHome, executablePath: "/usr/bin/claude",
                               supportDir: root.appendingPathComponent("support"))
        m.workspaceStore = store
        return m
    }

    private func accepted(_ config: URL, _ cwd: String) -> Bool {
        guard let data = try? Data(contentsOf: config),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let projects = json["projects"] as? [String: Any],
              let entry = projects[cwd] as? [String: Any] else { return false }
        return entry["hasTrustDialogAccepted"] as? Bool == true
    }

    private var defaultConfig: URL { root.appendingPathComponent(".claude.json") }
    private func profileConfig(_ slug: String) -> URL {
        root.appendingPathComponent(".claude-\(slug)/.claude.json")
    }

    func testTrustedWorkspaceUnderAProfileWritesThatProfilesConfigBeforeSpawn() throws {
        try store.add(folder: cwd, name: "repo").get()
        let host = SpawnTrustHost(config: profileConfig("team"), cwd: cwd)
        let tab = manager(host).commission(callsign: "w", cwd: cwd, claudeProfile: "team")
        XCTAssertNotNil(tab.claudeSessionID)
        XCTAssertEqual(host.trustedAtSpawn, true, "on disk before claude starts")
        XCTAssertTrue(accepted(profileConfig("team"), cwd))
        XCTAssertFalse(FileManager.default.fileExists(atPath: defaultConfig.path), "never the default's file")
    }

    func testTrustedWorkspaceUnderTheDefaultProfileWritesTheClaudeJSONBesideClaudeHome() throws {
        try store.add(folder: cwd).get()
        _ = manager(FakeTerminalHost()).commission(callsign: "w", cwd: cwd + "/")
        XCTAssertEqual(defaultConfig, ClaudeProfiles.globalConfigURL(slug: nil, defaultHome: claudeHome))
        XCTAssertTrue(accepted(defaultConfig, cwd), "keyed by the path claude is started in, slash dropped")
    }

    func testUntrustedWorkspaceWritesNothing() throws {
        try store.add(folder: cwd, trusted: false).get()
        let m = manager(FakeTerminalHost())
        _ = m.commission(callsign: "w", cwd: cwd)
        _ = m.commission(callsign: "w2", cwd: cwd, claudeProfile: "team")
        XCTAssertFalse(FileManager.default.fileExists(atPath: defaultConfig.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: profileConfig("team").path))
    }

    func testAFolderThatIsNoWorkspaceOrOnlyInsideOneWritesNothing() throws {
        try store.add(folder: cwd).get()
        let inside = cwd + "/sub"
        try FileManager.default.createDirectory(atPath: inside, withIntermediateDirectories: true)
        let m = manager(FakeTerminalHost())
        _ = m.commission(callsign: "w", cwd: inside)
        _ = m.commission(callsign: "w2", cwd: root.path)
        XCTAssertFalse(FileManager.default.fileExists(atPath: defaultConfig.path))
    }

    func testAShellInATrustedWorkspaceWritesNothing() throws {
        try store.add(folder: cwd).get()
        let bash = AgentType(id: "bash", displayName: "Bash", executableName: "zsh", defaultArgs: ["-il"],
                             symbolName: "terminal")
        _ = manager(FakeTerminalHost()).commission(callsign: "sh", cwd: cwd, agentType: bash)
        XCTAssertFalse(FileManager.default.fileExists(atPath: defaultConfig.path))
    }

    func testTurningTrustOffStopsTheNextTab() throws {
        let w = try store.add(folder: cwd).get()
        XCTAssertTrue(store.trusts(cwd: cwd))
        try store.update(w.id, trusted: false).get()
        XCTAssertFalse(store.trusts(cwd: cwd))
        _ = manager(FakeTerminalHost()).commission(callsign: "w", cwd: cwd)
        XCTAssertFalse(FileManager.default.fileExists(atPath: defaultConfig.path))
    }
}

/// Records whether the folder was already trusted when the tab's process was spawned.
@MainActor
private final class SpawnTrustHost: TerminalHost {
    let config: URL
    let cwd: String
    private(set) var trustedAtSpawn: Bool?

    init(config: URL, cwd: String) {
        self.config = config
        self.cwd = cwd
    }

    func spawn(executable: String, args: [String], env: [String: String], cwd: String,
               onExit: @escaping @Sendable (Int32?) -> Void) -> TerminalHandle {
        let json = (try? Data(contentsOf: config)).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
        let entry = (json?["projects"] as? [String: Any])?[self.cwd] as? [String: Any]
        trustedAtSpawn = entry?["hasTrustDialogAccepted"] as? Bool == true
        return FakeTerminalHost.Handle(pid: 7)
    }

    func send(_ handle: TerminalHandle, text: String) {}
}

/// `workspace_list` / `workspace_add` / `workspace_update` / `workspace_remove`: the same store
/// as Settings, the texts the McpTools design gives, never to an ACP tab.
@MainActor
final class WorkspaceToolsTests: XCTestCase {
    private var root: URL!
    private var manager: SessionManager!
    private var store: WorkspaceStore!
    private var server: MCPServer!

    override func setUp() async throws {
        try await super.setUp()
        root = FileManager.default.temporaryDirectory.appendingPathComponent("workspace-tools-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        manager = SessionManager(host: FakeTerminalHost(), claudeHome: root.appendingPathComponent(".claude"),
                                 executablePath: "/bin/echo")
        store = WorkspaceStore(supportDir: root.appendingPathComponent("support"))
        manager.workspaceStore = store
        manager.register(AgentSession(callsign: "alice", cwd: "/a", token: "A"), handle: FakeTerminalHost.Handle(pid: 1))
        server = MCPServer(bridge: BridgeCore(manager: manager, idGenerator: { "id" }))
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: root)
        try await super.tearDown()
    }

    private func folder(_ name: String) throws -> String {
        let url = root.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url.path
    }

    @discardableResult
    private func call(_ name: String, _ args: [String: Any] = [:], _ caller: MCPCaller = .session("A")) throws
        -> (isError: Bool, text: String) {
        let request: [String: Any] = ["jsonrpc": "2.0", "id": 1, "method": "tools/call",
                                      "params": ["name": name, "arguments": args]]
        let data = try JSONSerialization.data(withJSONObject: request)
        let reply = try XCTUnwrap(JSONSerialization.jsonObject(with: server.handle(requestData: data, caller: caller))
            as? [String: Any])
        let result = try XCTUnwrap(reply["result"] as? [String: Any])
        return (result["isError"] as? Bool ?? false,
                (result["content"] as? [[String: Any]])?.first?["text"] as? String ?? "")
    }

    private func toolNames(_ caller: MCPCaller) throws -> Set<String> {
        let data = Data(#"{"jsonrpc":"2.0","id":1,"method":"tools/list"}"#.utf8)
        let reply = try XCTUnwrap(JSONSerialization.jsonObject(with: server.handle(requestData: data, caller: caller))
            as? [String: Any])
        let tools = (reply["result"] as? [String: Any])?["tools"] as? [[String: Any]] ?? []
        return Set(tools.compactMap { $0["name"] as? String })
    }

    func testAddDefaultsTheNameAndReportsIt() throws {
        let devbox = try folder("workbench")
        let r = try call("workspace_add", ["folder": devbox + "/"])
        XCTAssertFalse(r.isError, r.text)
        XCTAssertEqual(r.text, "Added workbench \u{2192} \(devbox)")
        XCTAssertEqual(store.workspaces.first?.trusted, true)
        let untrusted = try call("workspace_add", ["folder": try folder("x"), "name": "spike", "trusted": false])
        XCTAssertEqual(untrusted.text, "Added spike \u{2192} \(root.path)/x")
        XCTAssertEqual(store.workspace(named: "spike")?.trusted, false)
    }

    func testListGivesNameFolderExistsAndTrustInOrder() throws {
        XCTAssertEqual(try call("workspace_list").text, "[]")
        let a = try folder("admiral")
        try call("workspace_add", ["folder": a])
        try call("workspace_add", ["folder": try folder("spike"), "trusted": false])
        try FileManager.default.removeItem(atPath: root.appendingPathComponent("spike").path)
        let r = try call("workspace_list")
        XCTAssertFalse(r.isError, r.text)
        let rows = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(r.text.utf8)) as? [[String: Any]])
        XCTAssertEqual(rows.count, 2)
        XCTAssertEqual(rows[0]["name"] as? String, "admiral")
        XCTAssertEqual(rows[0]["folder"] as? String, a)
        XCTAssertEqual(rows[0]["exists"] as? Bool, true)
        XCTAssertEqual(rows[0]["trusted"] as? Bool, true)
        XCTAssertEqual(rows[1]["exists"] as? Bool, false)
        XCTAssertEqual(rows[1]["trusted"] as? Bool, false)
        let keys = ["\"name\"", "\"folder\"", "\"exists\"", "\"trusted\""].map { r.text.range(of: $0)!.lowerBound }
        XCTAssertEqual(keys, keys.sorted(), "keys in the order the design lists them")
    }

    func testErrorsAreTextAnAgentCanActOn() throws {
        try call("workspace_add", ["folder": try folder("admiral")])
        try call("workspace_add", ["folder": try folder("hie")])
        let dup = try call("workspace_add", ["folder": try folder("other"), "name": "hie"])
        XCTAssertTrue(dup.isError)
        XCTAssertEqual(dup.text, "A workspace named hie already exists.")
        let missing = try call("workspace_add", ["folder": root.appendingPathComponent("x").path])
        XCTAssertEqual(missing.text, "Not a folder: \(root.path)/x")
        let unknown = try call("workspace_update", ["name": "hie2", "new_name": "y"])
        XCTAssertTrue(unknown.isError)
        XCTAssertEqual(unknown.text, "No workspace named hie2. Workspaces: admiral, hie.")
        XCTAssertEqual(try call("workspace_remove", ["name": "hie2"]).text,
                       "No workspace named hie2. Workspaces: admiral, hie.")
        XCTAssertEqual(store.workspaces.map(\.name), ["admiral", "hie"], "nothing changed")
    }

    func testUpdateRenamesRepointsAndChangesTrust() throws {
        try call("workspace_add", ["folder": try folder("hie")])
        let svc = try folder("hie-svc")
        let r = try call("workspace_update", ["name": "HIE", "new_name": "hie-svc", "folder": svc, "trusted": false])
        XCTAssertFalse(r.isError, r.text)
        XCTAssertEqual(r.text, "Updated hie-svc \u{2192} \(svc)")
        let w = try XCTUnwrap(store.workspace(named: "hie-svc"))
        XCTAssertEqual(w.expandedFolder, svc)
        XCTAssertFalse(w.trusted)
        XCTAssertEqual(try call("workspace_update", ["name": "hie-svc", "trusted": true]).text,
                       "Updated hie-svc \u{2192} \(svc)", "only the fields given change")
        XCTAssertEqual(store.workspace(named: "hie-svc")?.expandedFolder, svc)
    }

    func testRemoveForgetsItAndTheStorePublishes() throws {
        try call("workspace_add", ["folder": try folder("old-spike")])
        var changes = 0
        let sink = store.objectWillChange.sink { changes += 1 }
        defer { sink.cancel() }
        let r = try call("workspace_remove", ["name": "old-spike"])
        XCTAssertEqual(r.text, "Removed old-spike")
        XCTAssertTrue(store.workspaces.isEmpty)
        XCTAssertGreaterThan(changes, 0, "an open Settings pane redraws")
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent("old-spike").path))
    }

    func testACPTabCannotSeeOrCallThem() throws {
        var acp = AgentSession(callsign: "agent", cwd: "/", token: "P")
        acp.backend = .acp(agentName: "box")
        manager.register(acp)
        for name in MCPServer.workspaceToolNames {
            let r = try call(name, ["name": "x", "folder": root.path], .session("P"))
            XCTAssertTrue(r.isError && r.text.contains("not available to an ACP agent's tab"), "\(name): \(r.text)")
        }
        XCTAssertTrue(store.workspaces.isEmpty)
        XCTAssertTrue(try toolNames(.session("P")).isDisjoint(with: MCPServer.workspaceToolNames))
        XCTAssertTrue(MCPServer.workspaceToolNames.isSubset(of: try toolNames(.session("A"))))
        XCTAssertTrue(MCPServer.workspaceToolNames.isSubset(of: try toolNames(.operator)))
        XCTAssertEqual(Set(MCPServer.workspaceTools.compactMap { $0["name"] as? String }), MCPServer.workspaceToolNames)
    }

    func testChangingToolsSayExplicitUserAskOnly() {
        for tool in MCPServer.workspaceTools where tool["name"] as? String != "workspace_list" {
            XCTAssertTrue((tool["description"] as? String ?? "").hasPrefix(MCPServer.explicitAskOnly),
                          tool["name"] as? String ?? "")
        }
    }

    func testWithoutAStoreTheToolsSaySo() throws {
        manager.workspaceStore = nil
        XCTAssertEqual(try call("workspace_list").text, "workspaces are unavailable here")
    }
}
