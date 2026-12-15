import XCTest
@testable import AdmiralCore

/// The weekly-usage pills: which Keychain login a profile reads, how the endpoint's answer (not
/// the plan) decides whether they show, the endpoint's body, the pace math, and the per-profile
/// poll state.
@MainActor
final class WeeklyUsageTests: XCTestCase {
    // A whole number of seconds, so `now + left` and back are exact.
    private let now = Date(timeIntervalSinceReferenceDate: 800_000_000)
    private let day: TimeInterval = 86_400

    // MARK: - Keychain service per profile

    func testDefaultLoginIsTheBareService() {
        XCTAssertEqual(ClaudeCredential.keychainService(configDir: nil), "Claude Code-credentials")
    }

    /// Vectors from `printf %s '<path>' | shasum -a 256`, first 8 hex digits.
    func testProfileServiceIsTheConfigDirsHashPrefix() {
        XCTAssertEqual(ClaudeCredential.keychainService(configDir: "/Users/me/.claude-team"),
                       "Claude Code-credentials-1f39e545")
        XCTAssertEqual(ClaudeCredential.keychainService(configDir: "/Users/me/.claude-work"),
                       "Claude Code-credentials-1e91dd84")
    }

    /// claude hashes the NFC form: a decomposed "é" names the same item as the composed one.
    func testServiceHashesTheNFCForm() {
        let composed = "/Users/Jos\u{00E9}/.claude-team"
        let decomposed = "/Users/Jose\u{0301}/.claude-team"
        XCTAssertEqual(ClaudeCredential.keychainService(configDir: composed), "Claude Code-credentials-0dab9b5f")
        XCTAssertEqual(ClaudeCredential.keychainService(configDir: decomposed), "Claude Code-credentials-0dab9b5f")
    }

    /// The dir the usage read hashes is the very string the tab's claude gets as CLAUDE_CONFIG_DIR.
    func testUsageReadsTheLoginTheTabLaunchesWith() {
        let host = FakeTerminalHost()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("usage-\(UUID().uuidString)")
        let manager = SessionManager(
            host: host, claudeHome: root.appendingPathComponent(".claude"), executablePath: "/bin/zsh",
            defaultAgentType: .claudeZshRecipe(options: .default),
            appearanceStore: SessionAppearanceStore(defaults: defaults()),
            openSessionsStore: OpenSessionsStore(defaults: defaults()),
            supportDir: root.appendingPathComponent("support"),
            touchedReposStore: TouchedReposStore(defaults: defaults()))
        defer { try? FileManager.default.removeItem(at: root) }

        _ = manager.commission(callsign: "w", cwd: "/tmp", claudeProfile: "team")
        let launched = host.lastEnv["CLAUDE_CONFIG_DIR"]
        XCTAssertNotNil(launched)
        XCTAssertEqual(manager.claudeConfigDir(profile: "team"), launched)
        XCTAssertEqual(ClaudeCredential.keychainService(configDir: manager.claudeConfigDir(profile: "team")),
                       ClaudeCredential.keychainService(configDir: launched))
        XCTAssertNil(manager.claudeConfigDir(profile: nil), "the default login has no CLAUDE_CONFIG_DIR")
    }

    // MARK: - Credential and plan gate

    private func credentialJSON(tier: String?, subscription: String? = "max", token: String? = "tok-123") -> Data {
        var oauth: [String: Any] = ["refreshToken": "r", "expiresAt": 1]
        if let tier { oauth["rateLimitTier"] = tier }
        if let subscription { oauth["subscriptionType"] = subscription }
        if let token { oauth["accessToken"] = token }
        return try! JSONSerialization.data(withJSONObject: ["claudeAiOauth": oauth])
    }

    func testParsesTheKeychainJSON() {
        let c = ClaudeCredential.parse(credentialJSON(tier: "default_claude_max_20x"))
        XCTAssertEqual(c, ClaudeCredential(accessToken: "tok-123", subscriptionType: "max",
                                           rateLimitTier: "default_claude_max_20x"))
        XCTAssertEqual(c?.planName, "Max 20x")
        XCTAssertNil(ClaudeCredential.parse(credentialJSON(tier: "default_claude_max_20x", token: nil)))
        XCTAssertNil(ClaudeCredential.parse(credentialJSON(tier: "default_claude_max_20x", token: "")))
        XCTAssertNil(ClaudeCredential.parse(Data("not json".utf8)))
        XCTAssertNil(ClaudeCredential.parse(Data()))
        XCTAssertNil(ClaudeCredential.parse(Data(#"{"other":{}}"#.utf8)))
    }

    /// The plan is a name for the tooltip only; it never decides whether the pills show.
    func testPlanNames() {
        func plan(_ tier: String?, _ subscription: String?) -> String? {
            ClaudeCredential.parse(credentialJSON(tier: tier, subscription: subscription))?.planName
        }
        XCTAssertEqual(plan("default_claude_max_20x", "max"), "Max 20x")
        XCTAssertEqual(plan("default_claude_max_5x", "max"), "Max 5x")
        XCTAssertEqual(plan("default_raven", "team"), "Team")
        XCTAssertEqual(plan("default_claude_ai", "pro"), "Pro")
        XCTAssertEqual(plan(nil, "enterprise"), "Enterprise", "a missing tier")
        XCTAssertNil(plan(nil, nil), "nothing to name")
    }

    // MARK: - Endpoint body

    /// The live shape: precise and rounded figures, fractional seconds with a +00:00 offset,
    /// and a crowd of null keys.
    func testParsesTheLiveSevenDayBlock() throws {
        let body = #"""
        {"five_hour":{"utilization":12.0,"resets_at":"2026-12-05T20:00:00.591000+00:00"},
         "seven_day":{"utilization":67.0,"utilization_precise":66.5,"resets_at":"2026-12-09T15:00:00.591000+00:00"},
         "seven_day_oauth_apps":null,"seven_day_opus":null,"extra_usage":null}
        """#
        let usage = try XCTUnwrap(WeeklyUsage.parse(Data(body.utf8)))
        XCTAssertEqual(usage.utilization, 66.5)
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = TimeZone(identifier: "UTC")!
        let expected = utc.date(from: DateComponents(year: 2026, month: 12, day: 9, hour: 15))!
        XCTAssertEqual(usage.resetsAt.timeIntervalSince(expected), 0.591, accuracy: 0.001)
    }

    func testFallsBackToTheRoundedFigure() {
        let body = #"{"seven_day":{"utilization":67.0,"utilization_precise":null,"resets_at":"2026-12-09T15:00:00+00:00"}}"#
        XCTAssertEqual(WeeklyUsage.parse(Data(body.utf8))?.utilization, 67.0)
    }

    func testAnythingElseIsNoReading() {
        for body in [
            #"{"five_hour":{"utilization":1,"resets_at":"2026-12-09T15:00:00+00:00"}}"#,
            #"{"seven_day":null}"#,
            #"{"seven_day":{"utilization":null,"resets_at":"2026-12-09T15:00:00+00:00"}}"#,
            #"{"seven_day":{"utilization":5}}"#,
            #"{"seven_day":{"utilization":5,"resets_at":"next week"}}"#,
            #"{"seven_day":{"utilization":true,"resets_at":"2026-12-09T15:00:00+00:00"}}"#,
            #"{"error":{"type":"rate_limit_error"}}"#,
            "<html>",
        ] {
            XCTAssertNil(WeeklyUsage.parse(Data(body.utf8)), body)
        }
    }

    /// Only a JSON object with no `seven_day` (missing or null) says "no weekly limit"; a block
    /// that does not parse, or a body that is not JSON, is a failed read.
    func testOnlyAMissingWeekSaysNoWeeklyLimit() {
        for body in ["{}", #"{"seven_day":null}"#, #"{"five_hour":{"utilization":1,"resets_at":"2026-12-09T15:00:00+00:00"}}"#] {
            XCTAssertTrue(WeeklyUsage.reportsNoWeek(Data(body.utf8)), body)
        }
        for body in [#"{"seven_day":{"utilization":5}}"#, #"{"seven_day":"soon"}"#, "<html>", "[]", ""] {
            XCTAssertFalse(WeeklyUsage.reportsNoWeek(Data(body.utf8)), body)
        }
    }

    // MARK: - Pace

    /// `used` percent after `elapsedDays` of the 7-day window.
    private func pace(_ used: Double, elapsedDays: Double) -> UsagePace? {
        UsagePace.project(WeeklyUsage(utilization: used, resetsAt: now.addingTimeInterval((7 - elapsedDays) * day)),
                          now: now)
    }

    /// Half the week gone, so the projection is twice what is used.
    func testLevelBoundariesUnderTheLimit() {
        XCTAssertEqual(pace(29.95, elapsedDays: 3.5)?.level, .slow, "59.9")
        XCTAssertEqual(pace(30, elapsedDays: 3.5)?.level, .paced, "60")
        XCTAssertEqual(pace(42.45, elapsedDays: 3.5)?.level, .paced, "84.9")
        XCTAssertEqual(pace(42.5, elapsedDays: 3.5)?.level, .ideal, "85")
        XCTAssertEqual(pace(49.95, elapsedDays: 3.5)?.level, .ideal, "99.9")
        XCTAssertNil(pace(49.95, elapsedDays: 3.5)?.earlyBy)
        XCTAssertEqual(pace(50, elapsedDays: 3.5)?.level, .fast, "100: runs out right at the reset")
        XCTAssertEqual(pace(50, elapsedDays: 3.5)?.projected, 100)
    }

    /// With 5.25 days gone, the limit runs out 7 − 525/used days early: exactly 1 at 87.5%.
    func testFastVersusTooFastAtOneDayEarly() throws {
        let atOne = try XCTUnwrap(pace(87.5, elapsedDays: 5.25))
        XCTAssertEqual(atOne.earlyBy, day)
        XCTAssertEqual(atOne.level, .tooFast, "1.0 day early")
        let under = try XCTUnwrap(pace(525 / 6.01, elapsedDays: 5.25))
        XCTAssertEqual(under.earlyBy! / day, 0.99, accuracy: 1e-9)
        XCTAssertEqual(under.level, .fast, "0.99 day early")
    }

    func testAlreadyAtTheLimit() {
        XCTAssertEqual(pace(100, elapsedDays: 5)?.level, .tooFast, "two days of nothing left")
        XCTAssertEqual(pace(100, elapsedDays: 5)?.earlyBy, 2 * day)
        XCTAssertEqual(pace(103, elapsedDays: 6.5)?.level, .fast, "the reset is under a day away")
        XCTAssertEqual(pace(100, elapsedDays: 6)?.level, .tooFast, "exactly a day away")
    }

    /// Ten minutes into the week the rate is taken over ~3.4 h, never over the ten minutes.
    func testTooLittleOfTheWeekProjectsConservatively() throws {
        let tenMinutes = 10.0 / (24 * 60)
        let early = try XCTUnwrap(pace(1, elapsedDays: tenMinutes))
        XCTAssertEqual(early.projected, 50, accuracy: 1e-9, "1% over the 2% floor, not over ten minutes (1008%)")
        XCTAssertEqual(early.level, .slow)
        XCTAssertEqual(pace(0, elapsedDays: 0)?.level, .slow)
        XCTAssertEqual(pace(0, elapsedDays: 0)?.projected, 0)
        XCTAssertEqual(pace(3, elapsedDays: tenMinutes)?.projected ?? 0, 150, accuracy: 1e-9)
    }

    func testAReadingWhoseWeekIsOverSaysNothing() {
        XCTAssertNil(UsagePace.project(WeeklyUsage(utilization: 40, resetsAt: now), now: now))
        XCTAssertNil(UsagePace.project(WeeklyUsage(utilization: 40, resetsAt: now.addingTimeInterval(-60)), now: now))
    }

    func testLabels() {
        XCTAssertEqual(pace(22.5, elapsedDays: 3.5)?.label, "Slow · ends ~45%")
        XCTAssertEqual(pace(37.5, elapsedDays: 3.5)?.label, "Paced · ends ~75%")
        XCTAssertEqual(pace(47.5, elapsedDays: 3.5)?.label, "Ideal · ends ~95%")
        XCTAssertEqual(pace(49.95, elapsedDays: 3.5)?.label, "Ideal · ends ~99%", "never ~100% while it ends under")
        XCTAssertEqual(pace(350 / (7 - 14.0 / 24), elapsedDays: 3.5)?.label, "Fast · max ~14h early")
        XCTAssertEqual(pace(350 / 5.2, elapsedDays: 3.5)?.label, "Too fast · max 1.8d early")
        XCTAssertEqual(pace(50, elapsedDays: 3.5)?.label, "Fast · max at reset", "exactly 100%: not ~1h early")
        // 29 minutes early is "at reset"; 31 minutes rounds up to the hour floor, never ~0h.
        let reset29 = 350 / (7 - 29.0 / (24 * 60)), reset31 = 350 / (7 - 31.0 / (24 * 60))
        XCTAssertEqual(pace(reset29, elapsedDays: 3.5)?.label, "Fast · max at reset")
        XCTAssertEqual(pace(reset31, elapsedDays: 3.5)?.label, "Fast · max ~1h early")
        XCTAssertEqual(pace(100, elapsedDays: 6.99)?.label, "Fast · max ~1h early",
                       "already at the limit: how long until the reset, never \"at reset\"")
        XCTAssertEqual(UsagePace.percentLabel(66.5), "66.5%")
        XCTAssertEqual(UsagePace.percentLabel(0), "0.0%")
        XCTAssertEqual(UsagePace.percentLabel(100), "100.0%")
        XCTAssertEqual(UsagePace.spokenDuration(14 * 3_600), "about 14 hours")
        XCTAssertEqual(UsagePace.spokenDuration(600), "about 1 hour")
        XCTAssertEqual(UsagePace.spokenDuration(1.8 * day), "1.8 days")
    }

    // MARK: - Poller

    private final class Calls: @unchecked Sendable {
        var services: [String] = []
        var tokens: [String] = []
    }

    private func poller(credential: Data?, status: Int = 200, body: String? = nil, calls: Calls) -> UsagePoller {
        UsagePoller(
            readCredential: { service in calls.services.append(service); return credential },
            fetchUsage: { token in
                calls.tokens.append(token)
                return body.map { (status, Data($0.utf8)) }
            })
    }

    private let goodBody = #"{"seven_day":{"utilization_precise":66.5,"resets_at":"2026-12-09T15:00:00.591000+00:00"}}"#

    func testPollReadsTheProfilesOwnLogin() async {
        let calls = Calls()
        _ = await poller(credential: nil, calls: calls).poll(configDir: "/Users/me/.claude-team")
        _ = await poller(credential: nil, calls: calls).poll(configDir: nil)
        XCTAssertEqual(calls.services, ["Claude Code-credentials-1f39e545", "Claude Code-credentials"])
    }

    func testNoLoginNeverReachesTheEndpoint() async {
        let noToken = credentialJSON(tier: "default_claude_max_20x", token: nil)
        let emptyToken = credentialJSON(tier: "default_claude_max_20x", token: "")
        for credential in [nil, noToken, emptyToken, Data("x".utf8)] {
            let calls = Calls()
            let outcome = await poller(credential: credential, body: goodBody, calls: calls).poll(configDir: nil)
            XCTAssertEqual(outcome, .ineligible)
            XCTAssertTrue(calls.tokens.isEmpty, "the endpoint must not be asked without a login")
        }
    }

    /// A Team login (`team` / `default_raven`, as claude stores one) is asked and reads its
    /// week. Restoring a plan gate in `poll` (Max 20x only) fails here.
    func testATeamLoginReadsItsWeeklyUsage() async {
        let calls = Calls()
        let outcome = await poller(credential: credentialJSON(tier: "default_raven", subscription: "team", token: "tok-team"),
                                   body: goodBody, calls: calls).poll(configDir: "/Users/me/.claude-team")
        guard case let .read(usage, plan) = outcome else { return XCTFail("a Team login must read: \(outcome)") }
        XCTAssertEqual(usage.utilization, 66.5)
        XCTAssertEqual(plan, "Team")
        XCTAssertEqual(calls.tokens, ["tok-team"])
        var m = UsageMonitor()
        let at = usage.resetsAt.addingTimeInterval(-3.5 * day)
        m.record("team", outcome, account: nil, now: at)
        XCTAssertNotNil(pace(m.usage(for: "team")?.display(now: at)), "the Team profile's pills are drawn")
    }

    func testAnyPlanReadsTheEndpointWithItsToken() async {
        let logins: [(Data, String?)] = [
            (credentialJSON(tier: "default_claude_max_20x"), "Max 20x"),
            (credentialJSON(tier: "default_claude_max_5x"), "Max 5x"),
            (credentialJSON(tier: "default_claude_ai", subscription: "pro"), "Pro"),
            (credentialJSON(tier: nil, subscription: nil), nil),
        ]
        for (login, name) in logins {
            let calls = Calls()
            let outcome = await poller(credential: login, body: goodBody, calls: calls).poll(configDir: nil)
            guard case let .read(usage, plan) = outcome else { return XCTFail("\(name ?? "no plan"): \(outcome)") }
            XCTAssertEqual(usage.utilization, 66.5)
            XCTAssertEqual(plan, name)
            XCTAssertEqual(calls.tokens, ["tok-123"])
        }
    }

    /// A 200 with no `seven_day` at all: a plan without a weekly limit, hidden, not a failure.
    func testAnAnswerWithoutTheWeekIsIneligible() async {
        let team = credentialJSON(tier: "default_raven", subscription: "team")
        for body in ["{}", #"{"seven_day":null,"five_hour":null}"#, #"{"five_hour":{"utilization":1,"resets_at":"2026-12-09T15:00:00+00:00"}}"#] {
            let calls = Calls()
            let outcome = await poller(credential: team, body: body, calls: calls).poll(configDir: nil)
            XCTAssertEqual(outcome, .ineligible, body)
            XCTAssertEqual(calls.tokens, ["tok-123"], "asked, and the answer decided")
        }
    }

    func testAnyFailedReadIsFailedNeverACrash() async {
        let team = credentialJSON(tier: "default_raven", subscription: "team")
        let cases: [(Int, String, UsageFailure)] = [
            (401, goodBody, .signedOut), (403, goodBody, .signedOut), (429, goodBody, .unavailable),
            (500, "oops", .unavailable), (200, "<html>", .unavailable),
            (200, #"{"seven_day":{"utilization":5}}"#, .unavailable),
        ]
        for (status, body, why) in cases {
            let outcome = await poller(credential: team, status: status, body: body, calls: Calls()).poll(configDir: nil)
            XCTAssertEqual(outcome, .failed(plan: "Team", why: why), "\(status) \(body)")
        }
        let silent = await poller(credential: team, body: nil, calls: Calls()).poll(configDir: nil)
        XCTAssertEqual(silent, .failed(plan: "Team", why: .unavailable), "no answer at all")
    }

    /// Only the real app on the real ~/.claude reads logins; every test and probe launch reads none.
    func testOnlyTheRealAppReadsRealLogins() {
        let isolated = ["ADMIRAL_SUPPORT_DIR": "/Users/me/admiral-test/x", "ADMIRAL_PROFILE": "probe-1"]
        XCTAssertTrue(UsagePoller.readsRealLogins(realClaude: true, testClaudeHome: false, environment: [:]))
        XCTAssertTrue(UsagePoller.readsRealLogins(realClaude: true, testClaudeHome: false,
                                                  environment: ["ADMIRAL_SUPPORT_DIR": ""]), "empty = unset")
        XCTAssertFalse(UsagePoller.readsRealLogins(realClaude: true, testClaudeHome: false, environment: isolated),
                       "a UI test or probe (isolated support dir)")
        XCTAssertFalse(UsagePoller.readsRealLogins(realClaude: true, testClaudeHome: true, environment: [:]),
                       "-uiTestClaudeHome")
        XCTAssertFalse(UsagePoller.readsRealLogins(realClaude: false, testClaudeHome: false, environment: [:]),
                       "a test executable")
        var optIn = isolated; optIn["ADMIRAL_USAGE_LIVE"] = "1"
        XCTAssertTrue(UsagePoller.readsRealLogins(realClaude: true, testClaudeHome: false, environment: optIn),
                      "an isolated dev build that opts in")
        XCTAssertFalse(UsagePoller.readsRealLogins(realClaude: true, testClaudeHome: true, environment: optIn),
                       "never with a test claude home")
        XCTAssertFalse(UsagePoller.readsRealLogins(realClaude: false, testClaudeHome: false, environment: optIn),
                       "never with a test executable")
        XCTAssertFalse(UsagePoller.none.readsRealLogins)
        XCTAssertFalse(poller(credential: nil, calls: Calls()).readsRealLogins, "a fixture is not live unless it says so")
    }

    // MARK: - Status bar fit

    private func chip(_ least: Double, _ ideal: Double) -> StatusBarFit.Chip { .init(least: least, ideal: ideal) }

    func testEveryChipIsWholeWhenItAllFits() {
        let chips = [chip(40, 80), chip(40, 260), chip(55, 55)]
        XCTAssertEqual(StatusBarFit.widths(400, chips: chips), [80, 260, 55])
        XCTAssertEqual(StatusBarFit.widths(395, chips: chips), [80, 260, 55], "room to spare goes to no chip")
    }

    /// A long branch is cut to about 20 characters before the right end gives anything up.
    func testTheRightEndGetsWhatIsLeftAboveEachChipsComfort() {
        let chips = [chip(40, 80), chip(40, 260), chip(55, 55)]
        XCTAssertEqual(chips.map(\.comfort), [80, StatusBarFit.comfortWidth, 55])
        XCTAssertEqual(StatusBarFit.trailingRoom(600, chips: chips), 600 - 80 - 150 - 55)
        XCTAssertEqual(StatusBarFit.trailingRoom(200, chips: chips), 0, "never negative")
    }

    func testChipsAreCutToComfortFirstThenEvenlyTowardTheirLeast() {
        let chips = [chip(40, 80), chip(40, 260), chip(55, 55)]
        XCTAssertEqual(StatusBarFit.widths(80 + 150 + 55 + 40, chips: chips), [80, 190, 55],
                       "past comfort, only the chip still short grows")
        XCTAssertEqual(StatusBarFit.widths(80 + 150 + 55, chips: chips), [80, 150, 55])
        // 40 under comfort: from the least (40, 40, 55) the 155 left is shared evenly, the
        // first chip stopping at its comfort (80) and passing the rest on.
        XCTAssertEqual(StatusBarFit.widths(245, chips: chips), [80, 110, 55])
        XCTAssertEqual(StatusBarFit.widths(175, chips: chips), [60, 60, 55])
        XCTAssertEqual(StatusBarFit.widths(100, chips: chips), [40, 40, 55],
                       "never under the least: the checklist chip (least = ideal) is never cut")
    }

    /// Short of its floor a chip shows its icon alone, never an icon and a bare ellipsis; a
    /// short word is whole or icon alone, never cut.
    func testAChipShortOfItsFloorShowsItsIconAlone() {
        // "default" (whole or icon), a long branch (cut down to 72), the checklist (never shrinks).
        let word = StatusBarFit.Chip(least: 30, ideal: 80, floor: 80)
        let branch = StatusBarFit.Chip(least: 30, ideal: 260, floor: StatusBarFit.cutFloor)
        let checklist = chip(55, 55)
        let chips = [word, branch, checklist]
        XCTAssertEqual(StatusBarFit.widths(80 + 150 + 55, chips: chips), [80, 150, 55], "at comfort, all text")
        // 185 − 55: (30, 30) + 70 shared → 65 each. The word is 15 short of whole, the branch
        // 7 short of its floor: the word drops to its icon first, and the branch gets its room.
        XCTAssertEqual(StatusBarFit.widths(185, chips: chips), [30, 100, 55])
        // 155: after the word drops, the branch has 70, still short of 72: it drops too.
        XCTAssertEqual(StatusBarFit.widths(155, chips: chips), [30, 30, 55])
        XCTAssertEqual(StatusBarFit.widths(30 + 72 + 55, chips: chips), [30, 72, 55], "exactly the floor keeps its text")
        for room in stride(from: 0.0, through: 400, by: 1) {
            for (w, c) in zip(StatusBarFit.widths(room, chips: chips), chips) {
                XCTAssertTrue(w <= c.least + 0.001 || w >= c.floor - 0.001, "\(room): \(w) between \(c.least) and \(c.floor)")
            }
        }
        XCTAssertEqual(chip(40, 260).floor, 40, "no floor given: cut down to its least, as before")
        XCTAssertEqual(StatusBarFit.Chip(least: 30, ideal: 50, floor: StatusBarFit.cutFloor).floor, 50, "never past whole")
        XCTAssertEqual(word.comfort, 80)
        XCTAssertFalse(StatusBarFit.isCut("default"))
        XCTAssertFalse(StatusBarFit.isCut("personal"), "8 characters")
        XCTAssertTrue(StatusBarFit.isCut("~/work/app"))
    }

    /// How each left chip gives up width is decided here, by its role and text, never in the view.
    func testEachChipsShrinkIsDecidedByItsRoleAndText() {
        XCTAssertEqual(StatusBarFit.shrink(role: StatusBarFit.Role.checklist, text: "2/5"), .never)
        XCTAssertEqual(StatusBarFit.shrink(role: StatusBarFit.Role.context, text: "230k / 1M"), .wholeOrIcon,
                       "a context value is never cut mid-number, though longer than 8 characters")
        XCTAssertEqual(StatusBarFit.shrink(role: StatusBarFit.Role.context, text: "458k"), .wholeOrIcon)
        XCTAssertEqual(StatusBarFit.shrink(role: "branch", text: "feature/ABC-1234"), .cut)
        XCTAssertEqual(StatusBarFit.shrink(role: "profile", text: "default"), .wholeOrIcon, "a short word")
    }

    /// The context chip (whole or icon alone) beside a long branch and the checklist: it keeps its
    /// text while it fits whole, then drops to its icon; the branch is cut, the checklist never.
    func testTheContextChipIsWholeOrItsIconAlone() {
        let branch = StatusBarFit.Chip(least: 30, ideal: 260, floor: StatusBarFit.cutFloor)
        let checklist = chip(55, 55)
        // A ring + "230k / 1M": 30 pt icon alone, 90 whole; its floor is its whole width.
        let context = StatusBarFit.Chip(least: 30, ideal: 90, floor: 90)
        let chips = [branch, checklist, context]
        XCTAssertEqual(StatusBarFit.widths(150 + 55 + 90, chips: chips), [150, 55, 90], "at comfort, all text")
        // Under comfort the room is shared evenly: at 235 both cut chips get 90, the context chip whole.
        XCTAssertEqual(StatusBarFit.widths(235, chips: chips), [90, 55, 90])
        // One point less and the context chip, short of whole, drops to its icon; the branch takes the room.
        XCTAssertEqual(StatusBarFit.widths(234, chips: chips), [149, 55, 30], "icon alone, never a cut number")
        XCTAssertEqual(StatusBarFit.widths(200, chips: chips), [115, 55, 30])
        for room in stride(from: 0.0, through: 400, by: 1) {
            let w = StatusBarFit.widths(room, chips: chips)[2]
            XCTAssertTrue(w <= 30.001 || w >= 89.999, "\(room): context at \(w)")
        }
    }

    func testTheRightEndGivesUpOneThingAtATime() {
        typealias S = StatusBarFit.Step
        XCTAssertEqual(StatusBarFit.steps(hasPR: true, showsUsage: true), [
            S(prFolded: false, paceCompact: false, showsPercent: true),
            S(prFolded: false, paceCompact: true, showsPercent: true),
            S(prFolded: false, paceCompact: true, showsPercent: false),
            S(prFolded: true, paceCompact: false, showsPercent: false),
            S(prFolded: true, paceCompact: true, showsPercent: false),
        ], "the pace's words, then the percent, then the PR chips (the pace taking back its words)")
        XCTAssertFalse(StatusBarFit.steps(hasPR: true, showsUsage: true).contains { $0.prFolded && $0.showsPercent },
                       "the percent never shows over a folded PR: its readiness outranks the figure")
        XCTAssertEqual(StatusBarFit.steps(hasPR: false, showsUsage: true).map(\.showsPercent), [true, true, false])
        XCTAssertEqual(StatusBarFit.steps(hasPR: true, showsUsage: false).map(\.prFolded), [false, true])
        XCTAssertEqual(StatusBarFit.steps(hasPR: false, showsUsage: false), [])
    }

    // MARK: - Monitor

    private func reading(_ used: Double, elapsedDays: Double, at t: Date) -> WeeklyUsage {
        WeeklyUsage(utilization: used, resetsAt: t.addingTimeInterval((7 - elapsedDays) * day))
    }

    func testPollsOncePerDistinctProfileEveryFiveMinutes() {
        var m = UsageMonitor()
        XCTAssertEqual(m.due(open: [nil, "team"], now: now), [nil, "team"], "at launch, each profile once")
        XCTAssertEqual(m.due(open: [nil, "team"], now: now.addingTimeInterval(1)), [], "already being polled")
        m.record(nil, .ineligible, account: nil, now: now)
        m.record("team", .failed(plan: nil, why: .unavailable), account: nil, now: now)
        XCTAssertEqual(m.due(open: [nil, "team"], now: now.addingTimeInterval(299)), [])
        XCTAssertEqual(m.due(open: [nil, "team", "personal"], now: now.addingTimeInterval(299)), ["personal"],
                       "a tab on a new profile is polled at once")
        XCTAssertEqual(m.due(open: [nil, "team"], now: now.addingTimeInterval(300)), [nil, "team"])
    }

    func testAProfileWithNoTabIsForgotten() {
        var m = UsageMonitor()
        _ = m.due(open: ["team"], now: now)
        m.record("team", .read(reading(10, elapsedDays: 1, at: now), plan: "Max 20x"), account: nil, now: now)
        XCTAssertNotNil(m.usage(for: "team"))
        _ = m.due(open: [nil], now: now.addingTimeInterval(1))
        XCTAssertNil(m.usage(for: "team"))
        XCTAssertEqual(m.due(open: ["team"], now: now.addingTimeInterval(2)), ["team"], "reopened: polled again at once")
    }

    func testNothingShowsBeforeTheFirstPoll() {
        XCTAssertNil(UsageMonitor().usage(for: nil))
    }

    func testASecondReadingChangesTheLevelWithoutRestart() {
        var m = UsageMonitor()
        _ = m.due(open: [nil], now: now)
        m.record(nil, .read(reading(22.5, elapsedDays: 3.5, at: now), plan: "Max 20x"), account: nil, now: now)
        XCTAssertEqual(level(m.usage(for: nil)?.display(now: now)), .slow)
        let later = now.addingTimeInterval(300)
        _ = m.due(open: [nil], now: later)
        m.record(nil, .read(reading(47.5, elapsedDays: 3.5, at: later), plan: "Max 20x"), account: nil, now: later)
        XCTAssertEqual(level(m.usage(for: nil)?.display(now: later)), .ideal)
    }

    func testTheLevelMovesBetweenPolls() {
        var m = UsageMonitor()
        m.record(nil, .read(reading(50, elapsedDays: 3.5, at: now), plan: nil), account: nil, now: now)
        let first = pace(m.usage(for: nil)?.display(now: now))
        let second = pace(m.usage(for: nil)?.display(now: now.addingTimeInterval(20 * 60)))
        XCTAssertNotNil(first); XCTAssertNotNil(second)
        XCTAssertLessThan(second!.projected, first!.projected, "the same reading projects lower as the week goes on")
    }

    func testAFailedPollKeepsTheLastReadingUntilItIsStale() {
        var m = UsageMonitor()
        m.record(nil, .read(reading(47.5, elapsedDays: 3.5, at: now), plan: "Max 20x"), account: nil, now: now)
        m.record(nil, .failed(plan: "Max 20x", why: .unavailable), account: nil, now: now.addingTimeInterval(300))
        XCTAssertEqual(level(m.usage(for: nil)?.display(now: now.addingTimeInterval(300))), .ideal)
        XCTAssertEqual(m.usage(for: nil)?.display(now: now.addingTimeInterval(30 * 60)).isKnown, true)
        XCTAssertEqual(m.usage(for: nil)?.display(now: now.addingTimeInterval(30 * 60 + 1)), .unknown,
                       "no level from a reading over 30 minutes old")
    }

    /// A plan without usage data, or a flaky first poll, never draws "Usage unavailable".
    func testAFailureBeforeAnyReadStaysHidden() {
        var m = UsageMonitor()
        m.record("team", .failed(plan: "Team", why: .unavailable), account: nil, now: now)
        XCTAssertEqual(m.usage(for: "team")?.display(now: now), .hidden)
        m.record("team", .failed(plan: "Team", why: .signedOut), account: nil, now: now.addingTimeInterval(300))
        XCTAssertEqual(m.usage(for: "team")?.display(now: now.addingTimeInterval(300)), .hidden, "still never read")
        m.record("team", .read(reading(37.5, elapsedDays: 3.5, at: now), plan: "Team"), account: nil, now: now)
        XCTAssertEqual(level(m.usage(for: "team")?.display(now: now)), .paced, "the first read shows it")
    }

    /// Once a profile has read, a failure goes unknown (after the kept reading ages out), never hidden.
    func testAFailureAfterAReadIsUnknown() {
        var m = UsageMonitor()
        m.record("team", .read(reading(37.5, elapsedDays: 3.5, at: now), plan: "Team"), account: nil, now: now)
        let late = now.addingTimeInterval(UsageMonitor.staleAfter + 1)
        m.record("team", .failed(plan: "Team", why: .unavailable), account: nil, now: late)
        XCTAssertEqual(m.usage(for: "team")?.display(now: late), .unknown)
        XCTAssertNil(m.usage(for: "team")?.display(now: late).pace, "unknown draws no pace")
        // An answer with no week since (a plan change) hides it again, and a failure after that stays hidden.
        m.record("team", .ineligible, account: nil, now: late)
        m.record("team", .failed(plan: "Team", why: .unavailable), account: nil, now: late)
        XCTAssertEqual(m.usage(for: "team")?.display(now: late), .hidden)
    }

    /// An expired sign-in (the profile's tabs idle past the token's life) says so, not "could not
    /// be read", and a good poll clears it.
    func testAnExpiredSignInIsToldApartFromAFailedRead() {
        var m = UsageMonitor()
        m.record("team", .read(reading(10, elapsedDays: 1, at: now), plan: "Max 20x"), account: nil,
                 now: now.addingTimeInterval(-UsageMonitor.staleAfter - 60))
        m.record("team", .failed(plan: "Max 20x", why: .signedOut), account: nil, now: now)
        XCTAssertEqual(m.usage(for: "team")?.display(now: now), .unknown)
        let expired = m.usage(for: "team")!
        for help in [expired.paceHelp(profile: "team", now: now) { _ in "x" },
                     expired.percentHelp(profile: "team", now: now) { _ in "x" }] {
            XCTAssertTrue(help.hasSuffix("""
                This profile\u{2019}s sign-in has expired. It renews the next time claude runs on this profile; \
                Admiral asks again every 5 minutes.
                """), help)
        }
        m.record("team", .failed(plan: "Max 20x", why: .unavailable), account: nil, now: now)
        XCTAssertTrue(m.usage(for: "team")!.paceHelp(profile: "team", now: now) { _ in "x" }
            .hasSuffix("The weekly usage could not be read. Admiral asks again every 5 minutes."))
        m.record("team", .failed(plan: "Max 20x", why: .signedOut), account: nil, now: now)
        m.record("team", .read(reading(10, elapsedDays: 1, at: now), plan: "Max 20x"), account: nil, now: now)
        XCTAssertNil(m.usage(for: "team")?.failure, "a good read clears the failure")
    }

    func testAPlanChangeAppliesAtTheNextPoll() {
        var m = UsageMonitor()
        m.record(nil, .ineligible, account: nil, now: now)
        XCTAssertEqual(m.usage(for: nil)?.display(now: now), .hidden)
        m.record(nil, .read(reading(37.5, elapsedDays: 3.5, at: now), plan: "Max 20x"), account: nil, now: now)
        XCTAssertEqual(level(m.usage(for: nil)?.display(now: now)), .paced, "the answer now has the week (a new plan, or /login)")
        m.record(nil, .ineligible, account: nil, now: now)
        XCTAssertEqual(m.usage(for: nil)?.display(now: now), .hidden, "no week any more: hidden, not unknown")
        XCTAssertNil(m.usage(for: nil)?.usage, "and its reading is dropped")
    }

    func testProfilesKeepTheirOwnReadings() {
        var m = UsageMonitor()
        m.record(nil, .read(reading(22.5, elapsedDays: 3.5, at: now), plan: "Max 20x"), account: "me@example.com", now: now)
        m.record("team", .read(reading(67.3, elapsedDays: 3.5, at: now), plan: "Max 20x"), account: "me@team.example", now: now)
        m.record("personal", .ineligible, account: nil, now: now)
        XCTAssertEqual(level(m.usage(for: nil)?.display(now: now)), .slow)
        XCTAssertEqual(level(m.usage(for: "team")?.display(now: now)), .tooFast)
        XCTAssertEqual(m.usage(for: "personal")?.display(now: now), .hidden)
    }

    func testTooltipsNameTheProfileAndTheNumbers() {
        let resets = now.addingTimeInterval(3.5 * day)
        let entry = ProfileUsage(eligible: true, plan: "Max 20x", account: "me@team.example",
                                 usage: WeeklyUsage(utilization: 47.5, resetsAt: resets), readAt: now)
        let help = entry.paceHelp(profile: "team", now: now) { _ in "Wed 15:00" }
        XCTAssertEqual(help, """
            Weekly usage pace \u{2014} Claude profile \u{201C}team\u{201D} (me@team.example, Max 20x)
            Ideal · ends ~95% \u{2014} 47.5% of the weekly limit used. At this pace the week ends near 95%.
            Resets Wed 15:00.
            """, "leads with the level's words: the compact pill draws only chevrons")
        XCTAssertEqual(entry.percentHelp(profile: "team", now: now) { _ in "Wed 15:00" }, """
            Weekly limit used \u{2014} Claude profile \u{201C}team\u{201D} (me@team.example, Max 20x)
            47.5% used; 95% projected at the reset, Wed 15:00.
            """)
        let fast = ProfileUsage(eligible: true, usage: WeeklyUsage(utilization: 350 / 5.2, resetsAt: resets), readAt: now)
        XCTAssertTrue(fast.paceHelp(profile: "default", now: now) { _ in "x" }
            .contains("Too fast · max 1.8d early \u{2014} 67.3% of the weekly limit used. "
                      + "At this pace the limit is reached 1.8 days before the reset."))
        let atReset = ProfileUsage(eligible: true, usage: WeeklyUsage(utilization: 50, resetsAt: resets), readAt: now)
        XCTAssertTrue(atReset.paceHelp(profile: "default", now: now) { _ in "x" }
            .contains("At this pace the limit is reached at about the reset."))
        let unknown = ProfileUsage(eligible: true, plan: "Max 20x")
        XCTAssertEqual(unknown.paceHelp(profile: "default", now: now) { _ in "x" }, """
            Weekly usage pace \u{2014} Claude profile \u{201C}default\u{201D} (Max 20x)
            The weekly usage could not be read. Admiral asks again every 5 minutes.
            """)
    }

    // MARK: - Which tabs bill a plan

    func testOnlyClaudeTabsOnAnthropicBillAPlan() {
        let claude = AgentSession(callsign: "c", agentType: .claudeCode, cwd: "/tmp")
        XCTAssertTrue(claude.billsClaudePlan)
        var onProfile = claude; onProfile.claudeProfile = "team"
        XCTAssertTrue(onProfile.billsClaudePlan)
        var custom = claude; custom.providerID = "kimi"
        XCTAssertFalse(custom.billsClaudePlan, "a CC Switch custom-model tab")
        var acp = AgentSession(callsign: "a", agentType: .acp(agentName: "codex"), cwd: "/tmp")
        acp.backend = .acp(agentName: "codex")
        XCTAssertFalse(acp.billsClaudePlan, "an ACP tab")
        let bash = AgentSession(callsign: "b", agentType: AgentType(id: "bash", displayName: "Bash", executableName: "zsh",
                                                                    defaultArgs: ["-il"], symbolName: "terminal"), cwd: "/tmp")
        XCTAssertFalse(bash.billsClaudePlan, "a shell")
    }

    // MARK: - Helpers

    private func level(_ display: UsageDisplay?) -> PaceLevel? { pace(display)?.level }

    private func pace(_ display: UsageDisplay?) -> UsagePace? {
        if case let .known(p) = display { return p }
        return nil
    }

    private func defaults() -> UserDefaults { UserDefaults(suiteName: "admiral-usage-\(UUID().uuidString)")! }

    func testAnAgentsStaleReadingHidesButAProfilesGoesUnknown() {
        let now = Date()
        let week = WeeklyUsage(utilization: 5, resetsAt: now.addingTimeInterval(6 * 86_400))
        let late = now.addingTimeInterval(UsageMonitor.staleAfter + 1)
        let agent = ProfileUsage(eligible: true, usage: week, readAt: now, agentName: "Builder")
        XCTAssertTrue(agent.display(now: now).isKnown)
        XCTAssertEqual(agent.display(now: late), .hidden, "stale agent reading")
        XCTAssertEqual(ProfileUsage(eligible: true, usage: nil, readAt: nil, agentName: "Builder")
            .display(now: now), .hidden, "no reading")
        let over = now.addingTimeInterval(7 * 86_400)
        let overAgent = ProfileUsage(eligible: true, usage: week, readAt: over, agentName: "Builder")
        XCTAssertEqual(overAgent.display(now: over), .hidden, "week over")
        let profile = ProfileUsage(eligible: true, usage: week, readAt: now)
        XCTAssertEqual(profile.display(now: late), .unknown, "a profile's stale reading stays unknown")
    }

    func testAnAgentsReadingNamesTheAgentInItsTooltips() {
        let now = Date()
        let u = ProfileUsage(
            eligible: true,
            usage: WeeklyUsage(utilization: 5, resetsAt: now.addingTimeInterval(6 * 86_400)),
            readAt: now, agentName: "Builder")
        XCTAssertTrue(u.paceHelp(profile: "ignored", now: now, formatDate: { _ in "Thu" })
            .hasPrefix("Weekly usage pace \u{2014} Agent \u{201C}Builder\u{201D}"))
        XCTAssertTrue(u.percentHelp(profile: "ignored", now: now, formatDate: { _ in "Thu" })
            .hasPrefix("Weekly limit used \u{2014} Agent \u{201C}Builder\u{201D}"))
    }
}

private extension UsageDisplay {
    var isKnown: Bool { if case .known = self { return true } else { return false } }
}
