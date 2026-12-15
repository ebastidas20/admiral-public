import XCTest
@testable import AdmiralCore

/// `profile_list`: Settings → Profiles over the bridge, read-only, for a claude tab (or the
/// operator) the user asked — never an ACP tab. Runs in a fixture home, so no real
/// `~/.claude-*` is touched.
@MainActor
final class ProfileToolsTests: XCTestCase {
    private var root: URL!
    private var home: URL!
    private var manager: SessionManager!
    private var server: MCPServer!

    override func setUp() async throws {
        try await super.setUp()
        root = FileManager.default.temporaryDirectory.appendingPathComponent("profile-tools-\(UUID().uuidString)")
        home = root.appendingPathComponent("home/.claude")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        manager = SessionManager(host: FakeTerminalHost(), claudeHome: home, executablePath: "/bin/echo")
        manager.claudeProfileStore = ClaudeProfileStore(supportDir: root.appendingPathComponent("support"))
        manager.register(AgentSession(callsign: "alice", cwd: "/a", token: "A"), handle: FakeTerminalHost.Handle(pid: 1))
        server = MCPServer(bridge: BridgeCore(manager: manager, idGenerator: { "id" }))
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: root)
        try await super.tearDown()
    }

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

    private func tools(_ caller: MCPCaller) throws -> [[String: Any]] {
        let data = Data(#"{"jsonrpc":"2.0","id":1,"method":"tools/list"}"#.utf8)
        let reply = try XCTUnwrap(JSONSerialization.jsonObject(with: server.handle(requestData: data, caller: caller))
            as? [String: Any])
        return (reply["result"] as? [String: Any])?["tools"] as? [[String: Any]] ?? []
    }

    private func toolNames(_ caller: MCPCaller) throws -> Set<String> {
        Set(try tools(caller).compactMap { $0["name"] as? String })
    }

    private func addProfile(_ profile: ClaudeProfile) throws {
        let store = try XCTUnwrap(manager.claudeProfileStore)
        try store.add(profile.slug)
        store.update(profile)
    }

    func testListShowsAccountFoldersAndDescription() throws {
        try addProfile(ClaudeProfile(slug: "team", restrictsFolders: true, allowedFolders: ["/work", "/client"],
                                     description: "Example Corp work — the Team plan"))
        try addProfile(ClaudeProfile(slug: "personal"))
        let dir = ClaudeProfiles.configDir(slug: "team", defaultHome: home)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data(#"{"oauthAccount":{"emailAddress":"me@team.example","organizationName":"Example Team"}}"#.utf8)
            .write(to: dir.appendingPathComponent(".claude.json"))

        let r = try call("profile_list")
        XCTAssertFalse(r.isError, r.text)
        let lines = r.text.split(separator: "\n").map(String.init)
        XCTAssertEqual(lines.count, 3)
        XCTAssertTrue(lines[0].hasPrefix("default — not signed in — folders: any — config: "), lines[0])
        XCTAssertTrue(lines[1].hasPrefix("team — me@team.example (Example Team) — folders: /work, /client — config: "), lines[1])
        XCTAssertTrue(lines[1].hasSuffix(" — use: Example Corp work — the Team plan"), lines[1])
        XCTAssertTrue(lines[2].hasPrefix("personal — not signed in — folders: any"), lines[2])
        XCTAssertTrue(lines[2].hasSuffix(" — use: (no description)"), lines[2])
        XCTAssertTrue(lines[0].hasSuffix("use: the ~/.claude login; used when no profile is given"), lines[0])

        manager.claudeProfileStore?.setFallback("team")
        let marked = try call("profile_list").text.split(separator: "\n").map(String.init)
        XCTAssertTrue(marked[1].hasPrefix("team [used when no profile is given] — me@team.example"), marked[1])
        XCTAssertTrue(marked[0].hasSuffix("used when no profile is given and team does not allow the folder"), marked[0])
        XCTAssertFalse(marked[2].contains("[used when"), marked[2])
    }

    /// Read-only: the only profile tool is the list, and calling a would-be writer is unknown.
    func testNoToolChangesProfiles() throws {
        XCTAssertEqual(MCPServer.profileToolNames, ["profile_list"])
        let all = try toolNames(.operator)
        XCTAssertEqual(all.filter { $0.hasPrefix("profile_") }, ["profile_list"])
        for name in ["profile_add", "profile_update", "profile_login", "profile_remove"] {
            let r = try call(name, ["name": "x"], .operator)
            XCTAssertEqual(r.text, "unknown tool: \(name)")
        }
        XCTAssertEqual(manager.claudeProfileStore?.all(), [])
        XCTAssertFalse(FileManager.default.fileExists(atPath: ClaudeProfiles.configDir(slug: "x", defaultHome: home).path))
    }

    func testACPTabCannotSeeOrCallIt() throws {
        var acp = AgentSession(callsign: "agent", cwd: "/", token: "P")
        acp.backend = .acp(agentName: "box")
        manager.register(acp)
        let r = try call("profile_list", [:], .session("P"))
        XCTAssertTrue(r.isError && r.text.contains("not available to an ACP agent's tab"), r.text)
        XCTAssertFalse(try toolNames(.session("P")).contains("profile_list"))
        XCTAssertTrue(try toolNames(.session("A")).contains("profile_list"), "a claude tab sees it")
        XCTAssertFalse(try call("profile_list", [:], .operator).isError)
    }

    /// The list opens with the explicit-ask rule, and the tools that take a profile tell the
    /// agent to pick by description only on the user's word.
    func testDescriptionsSayExplicitUserAskOnly() throws {
        let listed = try tools(.session("A"))
        func description(_ name: String) -> String {
            listed.first { $0["name"] as? String == name }?["description"] as? String ?? ""
        }
        XCTAssertTrue(description("profile_list").hasPrefix("ONLY call this when the user has explicitly asked "
            + "you about Claude account profiles in this conversation — never on your own initiative"))
        XCTAssertTrue(description("profile_list").contains("Profiles can't be added, changed or signed in over the bridge"))
        XCTAssertTrue(description("commission").contains("Pass one only when the user asked for that profile, or "
            + "asked for a tab whose work matches a profile's description in profile_list — never pick one on your own."))
        XCTAssertTrue(description("schedule_set").contains("Set `profile` only when the user asked for that profile "
            + "or for work matching its description in profile_list."))
    }

    /// `profile` is optional; "default" (or nothing) is the default login, never an unknown profile.
    func testCommissionTakesDefaultAsNoProfile() throws {
        let cwd = FileManager.default.temporaryDirectory.path
        for args: [String: Any] in [["callsign": "w1", "cwd": cwd],
                                    ["callsign": "w2", "cwd": cwd, "profile": "default"]] {
            let r = try call("commission", args)
            XCTAssertFalse(r.text.contains("unknown profile"), r.text)
            XCTAssertFalse(r.text.contains("profile="), "no profile on the tab: \(r.text)")
        }
        XCTAssertTrue(try call("commission", ["callsign": "w3", "cwd": cwd, "profile": "nope"]).text
            .contains("unknown profile 'nope'"))
    }

    func testDescriptionPersistsAndLegacyDecodesEmpty() throws {
        try addProfile(ClaudeProfile(slug: "team", description: "work"))
        let reread = ClaudeProfileStore(supportDir: root.appendingPathComponent("support"))
        XCTAssertEqual(reread.profile("team")?.description, "work")
        let data = Data(#"[{"slug":"team","restrictsFolders":true,"allowedFolders":["/w"]}]"#.utf8)
        XCTAssertEqual(try JSONDecoder().decode([ClaudeProfile].self, from: data),
                       [ClaudeProfile(slug: "team", restrictsFolders: true, allowedFolders: ["/w"])])
    }

    /// Settings saves each edit through these: the file holds it at once (a fresh store reads it),
    /// and only that field changes — the folder rule and the fallback mark survive.
    func testSetDescriptionAndColorWriteAtOnceAndTouchNothingElse() throws {
        let support = root.appendingPathComponent("support")
        let store = ClaudeProfileStore(supportDir: support)
        try store.add("client-work")
        store.update(ClaudeProfile(slug: "client-work", restrictsFolders: true, allowedFolders: ["/w"], isFallback: true))

        XCTAssertTrue(store.setDescription("client-work", "  Client work:\nbilling repos\r\nand reports  "))
        XCTAssertTrue(store.setColor("client-work", "#E5484D"))

        let reread = try XCTUnwrap(ClaudeProfileStore(supportDir: support).profile("client-work"))
        XCTAssertEqual(reread, ClaudeProfile(slug: "client-work", restrictsFolders: true, allowedFolders: ["/w"],
                                             description: "Client work: billing repos and reports", isFallback: true,
                                             colorHex: "#E5484D"))
        XCTAssertTrue(store.setColor("client-work", nil))
        XCTAssertNil(store.profile("client-work")?.colorHex)
        XCTAssertFalse(store.setDescription("missing", "x"), "an unlisted profile is reported, not invented")
        XCTAssertNil(store.profile("missing"))
    }

    func testLegacyProfileDecodesWithNoColor() throws {
        let data = Data(#"[{"slug":"team","description":"d","isFallback":false}]"#.utf8)
        XCTAssertNil(try JSONDecoder().decode([ClaudeProfile].self, from: data).first?.colorHex)
    }
}
