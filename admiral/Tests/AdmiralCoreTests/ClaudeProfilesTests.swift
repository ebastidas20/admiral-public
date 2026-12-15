import XCTest
@testable import AdmiralCore

/// Claude account profiles: a tab runs claude under another config dir (`CLAUDE_CONFIG_DIR`),
/// logged into another account. The default profile must stay exactly as before, and a
/// profile's folder rule must hold on every path into a tab.
@MainActor
final class ClaudeProfilesTests: XCTestCase {
    // MARK: - Names

    func testOnlySlugsAreProfileNames() {
        for good in ["team", "personal", "work-2", "a", "x1-y2-z3"] {
            XCTAssertTrue(ClaudeProfiles.isValidSlug(good), good)
        }
        for bad in ["", "Team", "my team", "team_", "-team", "team-", "a--b", "../x", "default",
                    "t.eam", String(repeating: "a", count: 33)] {
            XCTAssertFalse(ClaudeProfiles.isValidSlug(bad), bad)
        }
    }

    // MARK: - Launch env

    func testDefaultProfileLaunchesExactlyAsBefore() {
        let (manager, host, _) = makeManager()
        let session = manager.commission(callsign: "w", cwd: "/tmp")
        XCTAssertNil(session.claudeProfile)
        XCTAssertEqual(host.lastEnv["CLAUDE_CONFIG_DIR"], ProcessInfo.processInfo.environment["CLAUDE_CONFIG_DIR"],
                       "the default profile must not set (or change) CLAUDE_CONFIG_DIR")
    }

    func testProfileTabLaunchesWithItsConfigDir() {
        let (manager, host, home) = makeManager()
        let session = manager.commission(callsign: "w", cwd: "/tmp", claudeProfile: "team")
        XCTAssertEqual(session.claudeProfile, "team")
        XCTAssertEqual(host.lastEnv["CLAUDE_CONFIG_DIR"],
                       home.deletingLastPathComponent().appendingPathComponent(".claude-team").path)
        XCTAssertEqual(manager.claudeHome(for: session).lastPathComponent, ".claude-team")
    }

    func testANonSlugProfileIsRefusedBeforeItBecomesAPath() {
        let (manager, host, _) = makeManager()
        let session = manager.commission(callsign: "w", cwd: "/tmp", claudeProfile: "../evil")
        XCTAssertNil(session.claudeSessionID)
        XCTAssertTrue(host.spawned.isEmpty)
        XCTAssertTrue(manager.sessions.isEmpty)
    }

    func testRestoreRecordKeepsTheProfile() {
        let store = OpenSessionsStore(defaults: tempDefaults())
        let (manager, _, _) = makeManager(openSessions: store)
        let session = manager.commission(callsign: "w", cwd: "/tmp", claudeProfile: "team")
        XCTAssertEqual(store.all().first { $0.sessionID == session.claudeSessionID }?.claudeProfile, "team")
    }

    func testOlderRestoreRecordsDecodeOnTheDefaultProfile() throws {
        let json = #"[{"cwd":"/tmp","sessionID":"s","callsign":"c"}]"#
        let records = try JSONDecoder().decode([OpenSessionRecord].self, from: Data(json.utf8))
        XCTAssertNil(records.first?.claudeProfile)
    }

    // MARK: - Status reads the profile's own sessions/

    func testStatusIsReadFromTheProfilesSessionFile() throws {
        let (manager, _, home) = makeManager()
        let session = manager.commission(callsign: "w", cwd: "/tmp", claudeProfile: "team")
        let sid = try XCTUnwrap(session.claudeSessionID)
        let sessionsDir = ClaudeProfiles.configDir(slug: "team", defaultHome: home).appendingPathComponent("sessions")
        try FileManager.default.createDirectory(at: sessionsDir, withIntermediateDirectories: true)
        let file = #"{"pid":4242,"sessionId":"\#(sid)","status":"busy","updatedAt":1}"#
        try Data(file.utf8).write(to: sessionsDir.appendingPathComponent("4242.json"))

        manager.refreshStatuses()

        XCTAssertEqual(manager.sessions.first { $0.id == session.id }?.status, .busy,
                       "a profile tab's claude writes its session file in the profile's dir, not ~/.claude")
    }

    // MARK: - Folder restriction

    func testRestrictedProfileOpensOnlyInItsFolders() throws {
        let root = temporaryDirectory()
        let repo = root.appendingPathComponent("repo"), sub = repo.appendingPathComponent("pkg")
        let sibling = root.appendingPathComponent("repo-other")
        for dir in [sub, sibling] { try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true) }
        let (manager, _, _) = makeManager(profiles: [ClaudeProfile(slug: "team", restrictsFolders: true,
                                                                  allowedFolders: [repo.path + "/"])])

        XCTAssertNil(manager.commission(callsign: "a", cwd: sibling.path, claudeProfile: "team").claudeSessionID,
                     "a folder that only shares the prefix is outside")
        XCTAssertNil(manager.commission(callsign: "b", cwd: root.path, claudeProfile: "team").claudeSessionID)
        XCTAssertEqual(manager.sessions.count, 0)

        XCTAssertNotNil(manager.commission(callsign: "c", cwd: repo.path, claudeProfile: "team").claudeSessionID)
        XCTAssertNotNil(manager.commission(callsign: "d", cwd: sub.path, claudeProfile: "team").claudeSessionID)
        XCTAssertEqual(manager.sessions.count, 2)
    }

    func testRestrictionOffOrOtherProfilesAreUnaffected() throws {
        let (manager, _, _) = makeManager(profiles: [
            ClaudeProfile(slug: "team", restrictsFolders: true, allowedFolders: ["/nonexistent-root"]),
            ClaudeProfile(slug: "personal", restrictsFolders: false, allowedFolders: ["/nonexistent-root"]),
        ])
        XCTAssertNotNil(manager.commission(callsign: "a", cwd: "/tmp").claudeSessionID, "default profile")
        XCTAssertNotNil(manager.commission(callsign: "b", cwd: "/tmp", claudeProfile: "personal").claudeSessionID)
        XCTAssertNil(manager.commission(callsign: "c", cwd: "/tmp", claudeProfile: "team").claudeSessionID)
    }

    func testRestrictedWithNoFoldersAllowsNothing() {
        XCTAssertFalse(ClaudeProfile(slug: "t", restrictsFolders: true).allows(cwd: "/tmp"))
    }

    func testReloadLeavesATabRunningWhenItsFolderWasTakenOffTheList() throws {
        let root = temporaryDirectory()
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let (manager, _, store) = makeManagerWithStore(profiles: [
            ClaudeProfile(slug: "team", restrictsFolders: true, allowedFolders: [root.path])])
        let session = manager.commission(callsign: "a", cwd: root.path, claudeProfile: "team")
        XCTAssertNotNil(session.claudeSessionID)
        store.update(ClaudeProfile(slug: "team", restrictsFolders: true, allowedFolders: ["/elsewhere"]))

        XCTAssertNil(manager.reload(session.id))
        XCTAssertEqual(manager.sessions.map(\.id), [session.id], "refused relaunch must not kill the tab")
    }

    func testRestoreSkipsARecordOutsideItsProfilesFolders() {
        let (manager, _, _) = makeManager(profiles: [
            ClaudeProfile(slug: "team", restrictsFolders: true, allowedFolders: ["/elsewhere"])])
        var record = OpenSessionRecord(cwd: "/tmp", sessionID: UUID().uuidString.lowercased(), callsign: "a")
        record.claudeProfile = "team"
        guard case .skip = manager.restorePlan(for: record) else {
            return XCTFail("a restricted profile's tab must not come back outside its folders")
        }
        record.claudeProfile = nil
        guard case .pty = manager.restorePlan(for: record) else { return XCTFail("default restores") }
    }

    // MARK: - Bridge commission

    func testBridgeCommissionHonoursTheProfileAndItsFolders() throws {
        let root = temporaryDirectory()
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let (manager, _, _) = makeManager(profiles: [
            ClaudeProfile(slug: "team", restrictsFolders: true, allowedFolders: [root.path])])
        let bridge = BridgeCore(manager: manager, goalsStore: GoalsStore(base: temporaryDirectory()))

        let unknown = bridge.commission(callsign: "a", cwd: root.path, profile: "nope")
        XCTAssertFalse(unknown.ok)
        XCTAssertTrue(unknown.message.contains("known: team"), unknown.message)

        let outside = bridge.commission(callsign: "b", cwd: "/tmp", profile: "team")
        XCTAssertFalse(outside.ok)
        XCTAssertTrue(outside.message.contains("opens only in"), outside.message)
        XCTAssertTrue(manager.sessions.isEmpty)

        let inside = bridge.commission(callsign: "c", cwd: root.path, profile: "team")
        XCTAssertTrue(inside.ok, inside.message)
        XCTAssertTrue(inside.message.contains("profile=team"), inside.message)
        XCTAssertEqual(manager.sessions.first?.claudeProfile, "team")
    }

    func testMCPCommissionPassesTheProfileThrough() async throws {
        let (manager, _, _) = makeManager(profiles: [
            ClaudeProfile(slug: "team", restrictsFolders: true, allowedFolders: ["/elsewhere"])])
        let mcp = MCPServer(bridge: BridgeCore(manager: manager, goalsStore: GoalsStore(base: temporaryDirectory())))
        let request: [String: Any] = [
            "jsonrpc": "2.0", "id": 1, "method": "tools/call",
            "params": ["name": "commission", "arguments": ["callsign": "a", "cwd": "/tmp", "profile": "team"]],
        ]
        let out = mcp.handle(requestData: try JSONSerialization.data(withJSONObject: request), caller: .operator)
        let text = String(decoding: out, as: UTF8.self)
        XCTAssertTrue(text.contains("opens only in"), text)
        XCTAssertTrue(manager.sessions.isEmpty)
    }

    // MARK: - Schedules

    func testScheduleValidatesItsProfileAndFolder() throws {
        let root = temporaryDirectory()
        let allowed = root.appendingPathComponent("work"), other = root.appendingPathComponent("other")
        for dir in [allowed, other] { try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true) }
        let (manager, _, store) = makeManagerWithStore(profiles: [
            ClaudeProfile(slug: "team", restrictsFolders: true, allowedFolders: [allowed.path])])
        let scheduler = SchedulerService(store: ScheduleStore(base: root.appendingPathComponent("sched")), backend: manager)
        scheduler.profiles = { store.all() }
        func spec(_ name: String, _ cwd: URL, _ profile: String?) -> ScheduleSpec {
            var s = ScheduleSpec(name: name, cron: "0 9 * * *", cwd: cwd.path, prompt: "hi")
            s.profile = profile
            return s
        }

        guard case let .failure(unknown) = scheduler.set(spec("a", allowed, "nope")) else { return XCTFail("unknown profile") }
        XCTAssertTrue(unknown.description.contains("known: team"), unknown.description)
        guard case let .failure(outside) = scheduler.set(spec("b", other, "team")) else { return XCTFail("outside folder") }
        XCTAssertTrue(outside.description.contains("opens only in"), outside.description)

        let saved = try scheduler.set(spec("c", allowed, "team")).get()
        XCTAssertEqual(saved.profile, "team")
        // Moving it out of the profile's folders later is refused too.
        guard case .failure = scheduler.set(ScheduleSpec(name: "c", cwd: other.path)) else {
            return XCTFail("a restricted schedule moved outside its folders")
        }
        XCTAssertEqual(try scheduler.set(spec("c", allowed, "")).get().profile, nil, "empty = unset (the fallback)")
        XCTAssertEqual(try scheduler.set(spec("c", allowed, "default")).get().profile, "default", "pinned to ~/.claude")
    }

    // MARK: - Fallback profile (used when none is given)

    func testResolveUsesTheFallbackOnlyWhereItsFolderRuleAllows() {
        let team = ClaudeProfile(slug: "team", restrictsFolders: true, allowedFolders: ["/work"], isFallback: true)
        let list = [team, ClaudeProfile(slug: "personal")]
        XCTAssertEqual(ClaudeProfiles.resolve(nil, cwd: "/work/app", among: list), "team")
        XCTAssertEqual(ClaudeProfiles.resolve("", cwd: "/work", among: list), "team")
        XCTAssertNil(ClaudeProfiles.resolve(nil, cwd: "/tmp", among: list), "outside its folders: the ~/.claude login")
        XCTAssertNil(ClaudeProfiles.resolve("default", cwd: "/work", among: list), "\"default\" is always ~/.claude")
        XCTAssertEqual(ClaudeProfiles.resolve("personal", cwd: "/work", among: list), "personal", "a given name wins")
        XCTAssertNil(ClaudeProfiles.resolve(nil, cwd: "/work", among: [ClaudeProfile(slug: "team")]), "no fallback marked")
    }

    func testStoreKeepsAtMostOneFallback() throws {
        let store = ClaudeProfileStore(supportDir: temporaryDirectory())
        for slug in ["a", "b"] { try store.add(slug) }
        store.setFallback("a")
        XCTAssertEqual(store.fallback?.slug, "a")
        store.update(ClaudeProfile(slug: "b", isFallback: true))
        XCTAssertEqual(store.all().filter(\.isFallback).map(\.slug), ["b"], "marking one clears the other")
        store.setFallback(nil)
        XCTAssertNil(store.fallback)
    }

    func testMCPCommissionWithNoProfileRunsUnderTheFallback() throws {
        let root = temporaryDirectory()
        let work = root.appendingPathComponent("work"), other = root.appendingPathComponent("other")
        for dir in [work, other] { try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true) }
        let (manager, host, store) = makeManagerWithStore(profiles: [
            ClaudeProfile(slug: "team", restrictsFolders: true, allowedFolders: [work.path], isFallback: true)])
        let bridge = BridgeCore(manager: manager)

        let inWork = bridge.commission(callsign: "w", cwd: work.path)
        XCTAssertTrue(inWork.ok && inWork.message.contains("profile=team"), inWork.message)
        XCTAssertEqual(host.lastEnv["CLAUDE_CONFIG_DIR"], ClaudeProfiles.configDir(slug: "team", defaultHome: manager.claudeHome).path)

        let elsewhere = bridge.commission(callsign: "o", cwd: other.path)
        XCTAssertTrue(elsewhere.ok && !elsewhere.message.contains("profile="), "outside its folders: \(elsewhere.message)")
        XCTAssertNil(host.lastEnv["CLAUDE_CONFIG_DIR"])

        let pinned = bridge.commission(callsign: "d", cwd: work.path, profile: "default")
        XCTAssertTrue(pinned.ok && !pinned.message.contains("profile="), pinned.message)
        XCTAssertNil(host.lastEnv["CLAUDE_CONFIG_DIR"], "\"default\" is the ~/.claude login even in the fallback's folder")
        _ = store
    }

    func testAScheduledRunWithNoProfileTakesTheFallbackAtRunTime() throws {
        let root = temporaryDirectory()
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let (manager, _, store) = makeManagerWithStore(profiles: [ClaudeProfile(slug: "team")])
        let before = try manager.openRunTab(name: "r1", cwd: root.path, scratch: true,
                                            target: .claude(provider: nil, model: "opus", effort: nil, profile: nil),
                                            outputSchema: nil).get()
        XCTAssertNil(manager.sessions.first { $0.id == before.id }?.claudeProfile, "no fallback yet")
        store.setFallback("team")
        let after = try manager.openRunTab(name: "r2", cwd: root.path, scratch: true,
                                           target: .claude(provider: nil, model: "opus", effort: nil, profile: nil),
                                           outputSchema: nil).get()
        XCTAssertEqual(manager.sessions.first { $0.id == after.id }?.claudeProfile, "team")
        let pinned = try manager.openRunTab(name: "r3", cwd: root.path, scratch: true,
                                            target: .claude(provider: nil, model: "opus", effort: nil, profile: "default"),
                                            outputSchema: nil).get()
        XCTAssertNil(manager.sessions.first { $0.id == pinned.id }?.claudeProfile)
    }

    func testAScheduledRunOpensItsTabUnderTheProfile() throws {
        let root = temporaryDirectory()
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let (manager, host, home) = makeManager(profiles: [ClaudeProfile(slug: "team")])
        let tab = try manager.openRunTab(name: "nightly", cwd: root.path, scratch: true,
                                         target: .claude(provider: nil, model: "opus", effort: nil, profile: "team"),
                                         outputSchema: nil).get()
        XCTAssertEqual(manager.sessions.first { $0.id == tab.id }?.claudeProfile, "team")
        XCTAssertEqual(host.lastEnv["CLAUDE_CONFIG_DIR"], ClaudeProfiles.configDir(slug: "team", defaultHome: home).path)
    }

    func testAScheduledRunOutsideARestrictedProfileSaysWhy() {
        let (manager, _, _) = makeManager(profiles: [
            ClaudeProfile(slug: "team", restrictsFolders: true, allowedFolders: ["/elsewhere"])])
        guard case let .failure(error) = manager.openRunTab(name: "n", cwd: "/tmp", scratch: true,
                                                            target: .claude(provider: nil, model: "opus", effort: nil, profile: "team"),
                                                            outputSchema: nil)
        else { return XCTFail("must be refused") }
        XCTAssertTrue(error.message.contains("opens only in"), error.message)
        XCTAssertTrue(manager.sessions.isEmpty)
    }

    func testSchedulesSavedBeforeProfilesDecodeOnTheDefault() throws {
        let schedule = Schedule(name: "n", cron: "0 9 * * *", cwd: "/tmp", prompt: "p", lastFire: Date())
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(schedule)) as? [String: Any])
        json.removeValue(forKey: "profile")
        let decoded = try JSONDecoder().decode(Schedule.self, from: JSONSerialization.data(withJSONObject: json))
        XCTAssertNil(decoded.profile)
    }

    func testAccountIsReadFromTheProfilesOwnConfig() throws {
        let root = temporaryDirectory()
        let home = root.appendingPathComponent(".claude")
        let dir = ClaudeProfiles.configDir(slug: "team", defaultHome: home)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data(#"{"oauthAccount":{"emailAddress":"a@example.com","organizationName":"Example"}}"#.utf8)
            .write(to: dir.appendingPathComponent(".claude.json"))
        XCTAssertEqual(ClaudeProfiles.account(slug: "team", defaultHome: home),
                       ClaudeProfiles.Account(email: "a@example.com", organization: "Example"))
        XCTAssertNil(ClaudeProfiles.account(slug: nil, defaultHome: home), "the default has not logged in here")
    }

    // MARK: - Provisioning

    func testProvisionLinksSharedPartsAndCopiesMCPServers() throws {
        let root = temporaryDirectory()
        let home = root.appendingPathComponent(".claude")
        let fm = FileManager.default
        try fm.createDirectory(at: home.appendingPathComponent("skills"), withIntermediateDirectories: true)
        try fm.createDirectory(at: home.appendingPathComponent("projects"), withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: home.appendingPathComponent("settings.json"))
        try Data(#"{"oauthAccount":{"x":1},"mcpServers":{"brain":{"command":"b"}}}"#.utf8)
            .write(to: root.appendingPathComponent(".claude.json"))

        let dir = try ClaudeProfiles.provision(slug: "team", defaultHome: home)

        XCTAssertEqual(dir.lastPathComponent, ".claude-team")
        for item in ["skills", "projects", "settings.json"] {
            XCTAssertEqual(try fm.destinationOfSymbolicLink(atPath: dir.appendingPathComponent(item).path),
                           home.appendingPathComponent(item).path, item)
        }
        XCTAssertFalse(fm.fileExists(atPath: dir.appendingPathComponent("sessions").path), "sessions/ stays per profile")
        let config = try JSONSerialization.jsonObject(
            with: Data(contentsOf: dir.appendingPathComponent(".claude.json"))) as? [String: Any]
        XCTAssertNotNil((config?["mcpServers"] as? [String: Any])?["brain"])
        XCTAssertNil(config?["oauthAccount"], "the account must never be copied into another profile")

        // Again: a file the profile made its own is left alone.
        try Data(#"{"mine":true}"#.utf8).write(to: dir.appendingPathComponent(".claude.json"))
        try ClaudeProfiles.provision(slug: "team", defaultHome: home)
        XCTAssertTrue(String(decoding: try Data(contentsOf: dir.appendingPathComponent(".claude.json")), as: UTF8.self)
            .contains("mine"))
    }

    func testStoreRoundTripsProfilesAndRefusesNonSlugs() throws {
        let store = ClaudeProfileStore(supportDir: temporaryDirectory())
        try store.add("team")
        try store.add("team")
        XCTAssertThrowsError(try store.add("Bad Name"))
        store.update(ClaudeProfile(slug: "team", restrictsFolders: true, allowedFolders: ["/r"]))
        XCTAssertEqual(store.all(), [ClaudeProfile(slug: "team", restrictsFolders: true, allowedFolders: ["/r"])])
        store.remove("team")
        XCTAssertEqual(store.all(), [])
    }

    // MARK: - Helpers

    private func makeManager(profiles: [ClaudeProfile] = [], openSessions: OpenSessionsStore? = nil)
        -> (SessionManager, FakeTerminalHost, URL) {
        let (manager, host, _) = makeManagerWithStore(profiles: profiles, openSessions: openSessions)
        return (manager, host, manager.claudeHome)
    }

    private func makeManagerWithStore(profiles: [ClaudeProfile] = [], openSessions: OpenSessionsStore? = nil)
        -> (SessionManager, FakeTerminalHost, ClaudeProfileStore) {
        let host = FakeTerminalHost()
        let root = temporaryDirectory()
        let manager = SessionManager(
            host: host,
            claudeHome: root.appendingPathComponent(".claude"),
            executablePath: "/bin/zsh",
            defaultAgentType: .claudeZshRecipe(options: .default),
            appearanceStore: SessionAppearanceStore(defaults: tempDefaults()),
            openSessionsStore: openSessions ?? OpenSessionsStore(defaults: tempDefaults()),
            supportDir: root.appendingPathComponent("support"),
            hookHelper: "/bin/admiral-hook",
            touchedReposStore: TouchedReposStore(defaults: tempDefaults())
        )
        let store = ClaudeProfileStore(supportDir: root.appendingPathComponent("support"))
        for p in profiles {
            try? store.add(p.slug)
            store.update(p)
        }
        manager.claudeProfileStore = store
        return (manager, host, store)
    }

    private func tempDefaults() -> UserDefaults {
        UserDefaults(suiteName: "admiral-test-\(UUID().uuidString)")!
    }

    private func temporaryDirectory() -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("admiral-profiles-\(UUID().uuidString)")
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }
}
