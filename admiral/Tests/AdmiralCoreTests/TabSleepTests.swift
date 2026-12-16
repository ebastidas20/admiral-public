import XCTest
@testable import AdmiralCore

@MainActor
final class TabSleepTests: XCTestCase {
    private let day: TimeInterval = 24 * 3600

    private func temp() -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("admiral-sleep-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    private func manager(host: FakeTerminalHost, claudeHome: URL? = nil, support: URL? = nil,
                         store: OpenSessionsStore? = nil,
                         appearance: SessionAppearanceStore? = nil) -> SessionManager {
        let defaults = { UserDefaults(suiteName: "admiral-test-\(UUID().uuidString)")! }
        // The app's recipe: one `zsh -ilc` command line, where `--session-id` becomes `--resume`.
        let recipe = AgentType(
            id: "claude_code", displayName: "Claude Code", executableName: "zsh",
            defaultArgs: ["-ilc", "claude --session-id \(SessionManager.sessionIDPlaceholder)"],
            symbolName: "sparkles")
        return SessionManager(
            host: host, claudeHome: claudeHome ?? temp(), executablePath: "/bin/zsh",
            defaultAgentType: recipe,
            appearanceStore: appearance ?? SessionAppearanceStore(defaults: defaults()),
            openSessionsStore: store ?? OpenSessionsStore(defaults: defaults()),
            supportDir: support ?? temp())
    }

    /// A Claude tab in a terminal, last active `ago` seconds before `now`.
    private func tab(_ now: Date, ago: TimeInterval, status: SessionStatus = .idle) -> AgentSession {
        var s = AgentSession(callsign: "t", cwd: "/x", claudeSessionID: UUID().uuidString.lowercased(), status: status)
        s.lastActivityAt = now.addingTimeInterval(-ago)
        return s
    }

    private func sleepable(_ sessions: [AgentSession], now: Date, selected: UUID? = nil,
                           goals: Set<UUID> = [], hours: Double = 24) -> [UUID] {
        TabSleepPolicy.sleepable(sessions: sessions, selectedID: selected, withOpenGoals: goals,
                                 now: now, threshold: TabSleepPolicy.threshold(hours: hours))
    }

    // MARK: - Policy

    func testOnlyATabInactiveForTheThresholdSleeps() {
        let now = Date()
        let stale = tab(now, ago: day + 1), fresh = tab(now, ago: day - 60)
        XCTAssertEqual(sleepable([stale, fresh], now: now), [stale.id])
    }

    func testAWorkingTabNeverSleepsHoweverOld() {
        let now = Date()
        let busy = tab(now, ago: 30 * day, status: .busy)
        XCTAssertEqual(sleepable([busy], now: now), [], "a busy tab keeps awake")
    }

    func testSelectedWaitingOrGoalCarryingTabsStayAwake() {
        let now = Date()
        let selected = tab(now, ago: 2 * day)
        var waiting = tab(now, ago: 2 * day); waiting.needsAttention = true
        let withGoals = tab(now, ago: 2 * day)
        XCTAssertEqual(sleepable([selected, waiting, withGoals], now: now, selected: selected.id,
                                 goals: [withGoals.id]), [])
    }

    func testScratchBashAndSleepingTabsAreSkipped() {
        let now = Date()
        var scratch = tab(now, ago: 2 * day); scratch.scratch = true
        var bash = tab(now, ago: 2 * day); bash.agentType = AgentType(
            id: "bash", displayName: "Bash", executableName: "zsh", defaultArgs: ["-il"], symbolName: "terminal")
        var asleep = tab(now, ago: 2 * day); asleep.asleep = true
        XCTAssertEqual(sleepable([scratch, bash, asleep], now: now), [])
    }

    func testThresholdIsClampedToOneHour() {
        XCTAssertEqual(TabSleepPolicy.threshold(hours: 0), 3600)
        XCTAssertEqual(TabSleepPolicy.threshold(hours: 0.5), 3600)
        XCTAssertEqual(TabSleepPolicy.threshold(hours: -4), 3600)
        XCTAssertEqual(TabSleepPolicy.threshold(hours: 2), 7200)
        let now = Date()
        let s = tab(now, ago: 3 * 3600)
        XCTAssertEqual(sleepable([s], now: now, hours: 2), [s.id], "a 2h setting sleeps a 3h-idle tab")
        XCTAssertEqual(sleepable([s], now: now, hours: 4), [])
        XCTAssertEqual(sleepable([tab(now, ago: 1800)], now: now, hours: 0), [], "0h never sleeps a 30m-idle tab")
    }

    // MARK: - Manager

    func testSleepStopsTheProcessAndKeepsTheTab() {
        let host = FakeTerminalHost()
        let m = manager(host: host)
        let keeper = m.commission(callsign: "keeper", cwd: "/a")
        host.nextPID = 5151
        let idle = m.commission(callsign: "idle", cwd: "/b")
        m.selectedID = keeper.id
        m.sleepIdleTabs(now: Date().addingTimeInterval(day + 1))
        // keeper is selected, so only `idle` sleeps — and only its process is stopped.
        XCTAssertEqual(host.terminatedPIDs, [5151])
        XCTAssertEqual(m.sessions.count, 2, "a sleeping tab stays in the list")
        let slept = m.sessions.first { $0.id == idle.id }
        XCTAssertEqual(slept?.asleep, true)
        XCTAssertNil(m.handle(for: idle.id), "no process behind a sleeping tab")
        XCTAssertEqual(m.sessions.first { $0.id == keeper.id }?.asleep, false)
    }

    func testTheSettingIsReadLiveEachSweep() {
        let host = FakeTerminalHost()
        let m = manager(host: host)
        let keeper = m.commission(callsign: "keeper", cwd: "/a")
        let idle = m.commission(callsign: "idle", cwd: "/b")
        m.selectedID = keeper.id
        var hours = 24.0
        m.sleepThresholdProvider = { TabSleepPolicy.threshold(hours: hours) }
        let later = Date().addingTimeInterval(3 * 3600)
        m.sleepIdleTabs(now: later)
        XCTAssertEqual(m.sessions.first { $0.id == idle.id }?.asleep, false, "24h keeps a 3h-idle tab")
        hours = 2
        m.sleepIdleTabs(now: later)
        XCTAssertEqual(m.sessions.first { $0.id == idle.id }?.asleep, true, "2h sleeps it on the next sweep")
    }

    func testAwakeResumesTheSameClaudeSession() throws {
        let host = FakeTerminalHost()
        let home = temp()
        let m = manager(host: host, claudeHome: home)
        let keeper = m.commission(callsign: "keeper", cwd: "/a")
        let idle = m.commission(callsign: "idle", cwd: "/b")
        let sid = try XCTUnwrap(idle.claudeSessionID)
        // The conversation had a turn, so there is a transcript to resume.
        let dir = home.appendingPathComponent("projects").appendingPathComponent(TranscriptLocator.encodeProjectDir("/b"))
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: dir.appendingPathComponent("\(sid).jsonl").path, contents: Data("{}\n".utf8))
        m.selectedID = keeper.id
        m.sleep(idle.id)

        let woke = try XCTUnwrap(m.awake(idle.id))
        XCTAssertEqual(woke.claudeSessionID, sid)
        XCTAssertFalse(woke.asleep)
        let args = try XCTUnwrap(host.spawned.last?.args).joined(separator: " ")
        XCTAssertTrue(args.contains("--resume \(sid)"), args)
        XCTAssertNotNil(m.handle(for: woke.id), "a process runs again")
        XCTAssertEqual(m.sessions.map(\.id).firstIndex(of: woke.id), 1, "same slot")
        XCTAssertNil(m.awake(woke.id), "awake on an awake tab does nothing")
    }

    // MARK: - Restart keeps the idle clock

    /// Writes a transcript for `sid` in `cwd` whose last write was `ago` seconds before `now`.
    private func transcript(home: URL, sid: String, cwd: String, ago: TimeInterval, now: Date) throws {
        let dir = home.appendingPathComponent("projects").appendingPathComponent(TranscriptLocator.encodeProjectDir(cwd))
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let file = dir.appendingPathComponent("\(sid).jsonl")
        try Data("{}\n".utf8).write(to: file)
        try FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(-ago)], ofItemAtPath: file.path)
    }

    func testARestartCarriesTheIdleClockOver() throws {
        let host = FakeTerminalHost(), home = temp(), now = Date()
        let m = manager(host: host, claudeHome: home)
        let sid = UUID().uuidString.lowercased()
        try transcript(home: home, sid: sid, cwd: "/b", ago: 20 * 3600, now: now)
        let record = OpenSessionRecord(cwd: "/b", sessionID: sid, callsign: "idle")
        let plan = m.restoreSleepPlan(for: record, now: now)
        XCTAssertFalse(plan.asleep, "20h idle is not yet 24h")
        let keeper = m.commission(callsign: "keeper", cwd: "/a")
        let tab = m.commission(callsign: "idle", cwd: "/b", sessionID: sid, resume: true)
        m.seedActivity(tab.id, at: plan.lastActivity)
        m.selectedID = keeper.id
        m.sleepIdleTabs(now: now.addingTimeInterval(3 * 3600))
        XCTAssertEqual(m.sessions.first { $0.id == tab.id }?.asleep, false, "23h in all: still awake")
        m.sleepIdleTabs(now: now.addingTimeInterval(4 * 3600 + 1))
        XCTAssertEqual(m.sessions.first { $0.id == tab.id }?.asleep, true, "24h counting the time before the restart")
    }

    func testATabAlreadyOverdueAtLaunchRestoresAsleep() throws {
        let home = temp(), now = Date()
        let m = manager(host: FakeTerminalHost(), claudeHome: home)
        let sid = UUID().uuidString.lowercased()
        try transcript(home: home, sid: sid, cwd: "/b", ago: 25 * 3600, now: now)
        XCTAssertTrue(m.restoreSleepPlan(for: OpenSessionRecord(cwd: "/b", sessionID: sid, callsign: "old"), now: now).asleep)
        var bash = OpenSessionRecord(cwd: "/b", sessionID: sid, callsign: "sh", agentTypeID: "bash")
        bash.asleep = nil
        XCTAssertFalse(m.restoreSleepPlan(for: bash, now: now).asleep, "bash never sleeps")
        let fresh = UUID().uuidString.lowercased()
        XCTAssertEqual(m.restoreSleepPlan(for: OpenSessionRecord(cwd: "/b", sessionID: fresh, callsign: "new"), now: now).asleep,
                       false, "no transcript: comes back awake")
    }

    /// Claude's startup write (idle, no turn before it) must not reset the restored stamp; a write
    /// while it works must.
    func testClaudesStartupWriteIsNotActivity() throws {
        let host = FakeTerminalHost(), home = temp()
        let m = manager(host: host, claudeHome: home)
        let tab = m.commission(callsign: "t", cwd: "/b")
        let sid = try XCTUnwrap(tab.claudeSessionID)
        let before = Date().addingTimeInterval(-20 * 3600)
        m.seedActivity(tab.id, at: before)
        let sessionsDir = home.appendingPathComponent("sessions")
        try FileManager.default.createDirectory(at: sessionsDir, withIntermediateDirectories: true)
        func write(_ status: String, _ updatedAt: Double) throws {
            let json: [String: Any] = ["pid": 4242, "sessionId": sid, "cwd": "/b", "status": status, "updatedAt": updatedAt]
            try JSONSerialization.data(withJSONObject: json).write(to: sessionsDir.appendingPathComponent("4242.json"))
        }
        try write("idle", Date().timeIntervalSince1970 * 1000)
        m.refreshStatuses()
        XCTAssertEqual(m.sessions.first?.lastActivityAt, before, "the startup write leaves the clock alone")
        try write("busy", Date().timeIntervalSince1970 * 1000 + 5)
        m.refreshStatuses()
        XCTAssertGreaterThan(try XCTUnwrap(m.sessions.first?.lastActivityAt), before.addingTimeInterval(3600),
                             "a write while working is activity")
    }

    func testCountsAsActivity() {
        XCTAssertFalse(SessionManager.countsAsActivity(fileStatus: "idle", was: .unknown))
        XCTAssertFalse(SessionManager.countsAsActivity(fileStatus: "idle", was: .idle))
        XCTAssertTrue(SessionManager.countsAsActivity(fileStatus: "idle", was: .busy), "a turn ending")
        XCTAssertTrue(SessionManager.countsAsActivity(fileStatus: "busy", was: .idle))
        XCTAssertTrue(SessionManager.countsAsActivity(fileStatus: "shell", was: .idle), "a background task")
    }

    /// Right-click → Sleep Tab: sleeps the tab even while it is the selected one.
    func testSleepingTheSelectedTabByHand() {
        let m = manager(host: FakeTerminalHost())
        let tab = m.commission(callsign: "t", cwd: "/b")
        XCTAssertEqual(m.selectedID, tab.id)
        m.sleep(tab.id)
        XCTAssertEqual(m.sessions.first?.asleep, true)
    }

    /// Every idle tab gets a notice (claude's `idle_prompt`), so one that blocked sleep would keep
    /// every unattended tab awake. A question still does.
    func testANoticeDoesNotKeepATabAwakeButAQuestionDoes() {
        let m = manager(host: FakeTerminalHost())
        let keeper = m.commission(callsign: "keeper", cwd: "/a")
        let noticed = m.commission(callsign: "noticed", cwd: "/b")
        let asking = m.commission(callsign: "asking", cwd: "/c")
        m.selectedID = keeper.id
        m.raiseNotice(noticed.id)
        m.raiseAttention(asking.id)
        m.sleepIdleTabs(now: Date().addingTimeInterval(day + 1))
        let slept = m.sessions.first { $0.id == noticed.id }
        XCTAssertEqual(slept?.asleep, true)
        XCTAssertEqual(slept?.flagged, false, "the Dock does not count a sleeping tab's notice")
        XCTAssertEqual(m.sessions.first { $0.id == asking.id }?.asleep, false)
    }

    /// Neither idle nudge reaches a sleeping tab: nothing is typed, nothing spawns, it stays asleep.
    /// The awake twin proves the same setup does nudge.
    func testTheWatchdogAndTheGoalsNudgeNeverWakeASleepingTab() throws {
        for asleep in [false, true] {
            for nudge in ["watchdog", "goals"] {
                let host = FakeTerminalHost(), support = temp(), now = Date()
                let m = manager(host: host, support: support)
                let tab = AgentSession(callsign: "t", agentType: .claudeCode, cwd: "/b",
                                       claudeSessionID: "sid-nudge", status: .idle, token: "tok-nudge")
                m.register(tab, handle: host.spawn(executable: "/bin/echo", args: [], env: [:], cwd: "/b",
                                                   onExit: { _ in }))
                let clock = IdleClock(), goals = GoalsStore(base: support)
                let watchdog = WatchdogService(
                    manager: m, stateStore: WatchdogStateStore(defaults: UserDefaults(suiteName: "admiral-test-\(UUID().uuidString)")!),
                    configProvider: { WatchdogConfig(enabled: nudge == "watchdog") }, idle: clock, notify: { _, _, _ in })
                let nudger = GoalsService(
                    manager: m, goalsStore: goals,
                    configProvider: { var c = GoalsNudgeConfig.default; c.enabled = nudge == "goals"; return c },
                    idle: clock, notify: { _, _, _ in })
                if nudge == "goals" {
                    goals.set(try SessionGoals.make(from: ["ship it"]).get(), forSession: "sid-nudge")
                } else {
                    AtomicAppend.line(try JSONEncoder().encode(PromptEvent(ts: "T", prompt: "/drive-ticket to PROD")),
                                      to: AdmiralPaths.promptsLog(base: support, token: "tok-nudge"))
                }
                // Armed and idling while awake, then asleep for the ticks that would nudge.
                watchdog.tick(now: now); nudger.tick(now: now)
                if asleep {
                    m.sleep(tab.id)
                    XCTAssertEqual(m.sessions.first?.asleep, true, "the fixture can sleep")
                }
                let spawns = host.spawned.count
                for hours in 1...3 {
                    let later = now.addingTimeInterval(Double(hours) * 3600)
                    m.refreshStatuses()
                    watchdog.tick(now: later); nudger.tick(now: later)
                }
                XCTAssertEqual(host.spawned.count, spawns, "\(nudge): nothing relaunched")
                XCTAssertEqual(m.sessions.first?.asleep, asleep, nudge)
                XCTAssertEqual(host.sent.isEmpty, asleep, "\(nudge), asleep \(asleep): \(host.sent)")
            }
        }
    }

    // MARK: - Never sleeps

    func testANeverSleepsTabIsNeverPicked() {
        let now = Date()
        var forever = tab(now, ago: 30 * day); forever.neverSleeps = true
        let stale = tab(now, ago: 30 * day)
        XCTAssertEqual(sleepable([forever, stale], now: now), [stale.id])
    }

    func testNeverSleepsSurvivesTheSweepAndSleepByHand() {
        let m = manager(host: FakeTerminalHost())
        let keeper = m.commission(callsign: "keeper", cwd: "/a")
        let tab = m.commission(callsign: "t", cwd: "/b")
        m.selectedID = keeper.id
        m.setNeverSleeps(tab.id, true)
        m.sleepIdleTabs(now: Date().addingTimeInterval(30 * day))
        XCTAssertEqual(m.sessions.first { $0.id == tab.id }?.asleep, false, "the sweep skips it")
        m.sleep(tab.id)
        XCTAssertEqual(m.sessions.first { $0.id == tab.id }?.asleep, false, "Sleep Tab is refused")
        m.setNeverSleeps(tab.id, false)
        m.sleepIdleTabs(now: Date().addingTimeInterval(30 * day))
        XCTAssertEqual(m.sessions.first { $0.id == tab.id }?.asleep, true, "Allow Sleep restores the sweep")
    }

    func testNeverSleepsOnASleepingTabWakesIt() throws {
        let host = FakeTerminalHost()
        let m = manager(host: host)
        let keeper = m.commission(callsign: "keeper", cwd: "/a")
        let tab = m.commission(callsign: "t", cwd: "/b")
        m.selectedID = keeper.id
        m.sleep(tab.id)
        m.setNeverSleeps(tab.id, true)
        let woke = try XCTUnwrap(m.sessions.first { $0.claudeSessionID == tab.claudeSessionID })
        XCTAssertFalse(woke.asleep)
        XCTAssertTrue(woke.neverSleeps)
        XCTAssertNotNil(m.handle(for: woke.id), "its claude runs again")
    }

    /// The flag rides the tab's saved look: a restart brings it back on, and a tab overdue at
    /// launch or saved asleep still comes back awake.
    func testNeverSleepsSurvivesARestart() throws {
        let home = temp(), now = Date()
        let looks = SessionAppearanceStore(defaults: UserDefaults(suiteName: "admiral-test-\(UUID().uuidString)")!)
        let first = manager(host: FakeTerminalHost(), claudeHome: home, appearance: looks)
        let tab = first.commission(callsign: "t", cwd: "/b")
        let sid = try XCTUnwrap(tab.claudeSessionID)
        first.setNeverSleeps(tab.id, true)

        let second = manager(host: FakeTerminalHost(), claudeHome: home, appearance: looks)
        try transcript(home: home, sid: sid, cwd: "/b", ago: 30 * day, now: now)
        var record = OpenSessionRecord(cwd: "/b", sessionID: sid, callsign: "t")
        XCTAssertFalse(second.restoreSleepPlan(for: record, now: now).asleep, "overdue, but never sleeps")
        record.asleep = true
        XCTAssertFalse(second.restoreSleepPlan(for: record, now: now).asleep, "saved asleep, but never sleeps")
        let restored = second.commission(callsign: "t", cwd: "/b", sessionID: sid, resume: true)
        XCTAssertTrue(restored.neverSleeps)
    }

    // MARK: - Messages wake a sleeping tab

    /// A manager with a sender tab and a sleeping `sleeper` tab, wake delivery on a fast clock.
    private func sleeperSetup() throws -> (SessionManager, FakeTerminalHost, AgentSession, String, URL) {
        let host = FakeTerminalHost(), home = temp()
        let m = manager(host: host, claudeHome: home)
        m.wakeDeliveryConfig = TabRun.Config(pollInterval: 0.02, injectReadyTimeout: 2,
                                             injectVerifyTimeout: 0.1, injectMaxAttempts: 2)
        let sender = m.commission(callsign: "sender", cwd: "/a")
        let sleeper = m.commission(callsign: "sleeper", cwd: "/b")
        m.selectedID = sender.id
        m.sleep(sleeper.id)
        return (m, host, sender, try XCTUnwrap(sleeper.claudeSessionID), home)
    }

    /// The woken claude's session file — what tells the delivery it has booted.
    private func boot(_ sid: String, home: URL) throws {
        let dir = home.appendingPathComponent("sessions")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let json: [String: Any] = ["pid": 4242, "sessionId": sid, "cwd": "/b", "status": "idle",
                                   "updatedAt": Date().timeIntervalSince1970 * 1000]
        try JSONSerialization.data(withJSONObject: json).write(to: dir.appendingPathComponent("4242.json"))
    }

    /// A hail to a sleeping tab wakes it, and the hail is typed once the resumed claude has
    /// booted — not into the shell still starting it — and re-typed until it lands.
    func testAHailWakesASleepingTabAndArrives() async throws {
        let (m, host, sender, sid, home) = try sleeperSetup()
        let result = BridgeCore(manager: m).hail(fromToken: sender.token, to: "sleeper", body: "wake-up-ping")
        XCTAssertTrue(result.ok, result.message)
        let woke = try XCTUnwrap(m.sessions.first { $0.claudeSessionID == sid })
        XCTAssertFalse(woke.asleep, "the hail woke it")
        XCTAssertNotNil(m.handle(for: woke.id))
        try await Task.sleep(nanoseconds: 150_000_000)
        XCTAssertFalse(host.sent.joined().contains("wake-up-ping"), "not typed before claude has booted")
        try boot(sid, home: home)
        let landed = await m.lastWakeDelivery?.value
        XCTAssertEqual(landed, false, "the fake transcript never gains it, so it was retried, then given up")
        XCTAssertEqual(host.sent.filter { $0.contains("wake-up-ping") }.count, 2, "typed, then re-typed once")
    }

    func testAnOperatorInjectWakesASleepingTab() async throws {
        let (m, host, _, sid, home) = try sleeperSetup()
        let result = BridgeCore(manager: m).inject(to: "sleeper", text: "operator-text")
        XCTAssertTrue(result.ok, result.message)
        XCTAssertEqual(m.sessions.first { $0.claudeSessionID == sid }?.asleep, false)
        try boot(sid, home: home)
        _ = await m.lastWakeDelivery?.value
        XCTAssertTrue(host.sent.joined().contains("operator-text"))
    }

    func testSettingGoalsOnASleepingTabWakesIt() throws {
        let (m, _, sender, sid, _) = try sleeperSetup()
        let result = BridgeCore(manager: m).setGoal(fromToken: sender.token, to: "sleeper", goals: ["ship the fix (tests)"])
        XCTAssertTrue(result.ok, result.message)
        XCTAssertEqual(m.sessions.first { $0.claudeSessionID == sid }?.asleep, false, result.message)
    }

    /// A group message @-tagging a sleeping member wakes it with the message; untagged and
    /// `@all` messages do not.
    func testOnlyATagWakesASleepingGroupMember() throws {
        let base = temp()
        let store = GroupStore(base: base)
        let service = GroupService(store: store)
        let sleeper = UUID(), awake = UUID()
        service.peers = { [GroupPeer(id: sleeper, callsign: "sleeper", status: .shell),
                           GroupPeer(id: awake, callsign: "awake", status: .idle)] }
        service.deliver = { _, _ in true }
        service.relevanceEnabled = { false }
        var woken: [(UUID, String)] = []
        service.wakeAndDeliver = { id, text in
            guard id == sleeper else { return false }
            woken.append((id, text)); return true
        }
        let group = try store.create(name: "crew", members: [sleeper, awake]).get()

        _ = try service.post(group: group.name, from: .human, text: "untagged chatter").get()
        _ = try service.post(group: group.name, from: .human, text: "@all heads up").get()
        XCTAssertTrue(woken.isEmpty, "untagged and @all wake no one")

        let tagged = try service.post(group: group.name, from: .human, text: "@sleeper please look").get()
        XCTAssertEqual(woken.map(\.0), [sleeper])
        XCTAssertTrue(woken.first?.1.contains("please look") == true, woken.first?.1 ?? "")
        XCTAssertEqual(tagged.woken, ["sleeper"])
        XCTAssertFalse(tagged.unreachable.contains("sleeper"))
    }

    func testABroadcastLeavesSleepingTabsAsleep() throws {
        let (m, _, sender, sid, _) = try sleeperSetup()
        _ = BridgeCore(manager: m).broadcast(fromToken: sender.token, body: "hello all")
        XCTAssertEqual(m.sessions.first { $0.claudeSessionID == sid }?.asleep, true)
    }

    func testASleepingTabRestoresAsleepAndWakesLater() throws {
        let host = FakeTerminalHost()
        let store = OpenSessionsStore(defaults: UserDefaults(suiteName: "admiral-test-\(UUID().uuidString)")!)
        let m = manager(host: host, store: store)
        let keeper = m.commission(callsign: "keeper", cwd: "/a")
        let idle = m.commission(callsign: "idle", cwd: "/b")
        m.selectedID = keeper.id
        m.sleep(idle.id)
        let record = try XCTUnwrap(store.all().first { $0.sessionID == idle.claudeSessionID })
        XCTAssertEqual(record.asleep, true)

        let spawnsBefore = host.spawned.count
        let m2 = manager(host: host, store: store)
        let restored = m2.restoreAsleep(record, agentType: .claudeCode)
        XCTAssertEqual(host.spawned.count, spawnsBefore, "restore spawns nothing for a sleeping tab")
        XCTAssertTrue(restored.asleep)
        let woke = try XCTUnwrap(m2.awake(restored.id))
        XCTAssertEqual(woke.claudeSessionID, idle.claudeSessionID)
        XCTAssertEqual(store.all().first { $0.sessionID == idle.claudeSessionID }?.asleep, nil,
                       "awake writes the record back as awake")
    }
}
