import AppKit
import SwiftUI
import AdmiralCore

/// `-probeProfilesUI <dir>`: Claude account profiles drawn into PNGs from fixtures, dark and
/// light — Settings → Profiles (default selected, a restricted profile selected, one with no
/// folders, no extra profiles at all), the New Session form (default, and a profile chosen with a
/// folder it refuses), and the bottom bar's pill. Then the New form's create path is driven
/// with a profile and the tab is checked to run under it. Last, the bottom bar's weekly-usage
/// pills at every pace level and per profile, from fixture logins (`UsageProbe.swift`). Before
/// those, Settings → Workspaces and the New form's Workspace menu (`WorkspacesProbe.swift`).
///
/// Run it isolated twice over: `ADMIRAL_SUPPORT_DIR` (the profile list) AND `-uiTestClaudeHome
/// <tmp>/.claude` (the fixture accounts, and where the launched tab's config dir goes), or it
/// refuses. Writes `<dir>/proof.txt` and exits 1 on any FAIL.
extension AppModel {
    func runProfilesUIProbe(dir: String) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            var lines: [String] = []
            func check(_ name: String, _ ok: Bool, _ detail: String) {
                lines.append("\(ok ? "PASS" : "FAIL")  \(name) — \(detail)")
            }
            func finish() -> Never {
                let failed = lines.contains { $0.hasPrefix("FAIL") }
                lines.insert("profiles-ui: \(failed ? "FAIL" : "PASS")", at: 0)
                try? (lines.joined(separator: "\n") + "\n")
                    .write(toFile: dir + "/proof.txt", atomically: true, encoding: .utf8)
                exit(failed ? 1 : 0)
            }
            try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
            let home = self.sessions.claudeHome
            guard ProcessInfo.processInfo.environment["ADMIRAL_SUPPORT_DIR"].map({ !$0.isEmpty }) == true,
                  home != SessionManager.defaultClaudeHome,
                  let store = self.sessions.claudeProfileStore else {
                check("isolated", false, "needs ADMIRAL_SUPPORT_DIR and -uiTestClaudeHome; refusing to touch real accounts")
                finish()
            }

            // Fixture accounts: the default and `team` signed in, `personal` and `locked` not.
            let fm = FileManager.default
            func signIn(_ slug: String?, _ email: String, _ org: String?) {
                let url = ClaudeProfiles.globalConfigURL(slug: slug, defaultHome: home)
                try? fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                var oauth: [String: Any] = ["emailAddress": email]
                if let org { oauth["organizationName"] = org }
                try? JSONSerialization.data(withJSONObject: ["oauthAccount": oauth]).write(to: url)
            }
            try? fm.createDirectory(at: home, withIntermediateDirectories: true)
            let work = home.deletingLastPathComponent().appendingPathComponent("work")
            let client = home.deletingLastPathComponent().appendingPathComponent("client-repo")
            for folder in [work, client] { try? fm.createDirectory(at: folder, withIntermediateDirectories: true) }

            func draw<V: View>(_ name: String, _ view: V, _ size: NSSize, dark: Bool) async {
                let file = name + (dark ? "" : "-light") + ".png"
                let ok = await self.renderOffscreen(view, size: size, dark: dark, to: dir + "/" + file)
                check("\(name) drawn\(dark ? "" : " (light)")", ok, file)
            }
            func pane(_ selected: String?) -> some View {
                ProfilesSettingsView(selected: selected).frame(width: 640).background(Theme.surface)
            }

            // Nothing added yet: the list holds only the default, and the New form still offers it.
            for dark in [true, false] {
                await draw("profiles-none", pane(nil), NSSize(width: 640, height: 820), dark: dark)
                self.newSessionMode = .claudeCode
                await draw("new-form-default", NewTerminalForm().background(Theme.contentBackground),
                           NSSize(width: 460, height: 420), dark: dark)
            }

            signIn(nil, "me@example.com", nil)
            signIn("team", "me@team.example", "Example Team")
            for slug in ["team", "personal", "locked"] {
                try? ClaudeProfiles.provision(slug: slug, defaultHome: home)
                try? store.add(slug)
            }
            store.update(ClaudeProfile(slug: "team", restrictsFolders: true, allowedFolders: [work.path, client.path],
                                       description: "Work repos — the company Team plan"))
            store.update(ClaudeProfile(slug: "personal", description: "Side projects on my own Pro plan"))
            store.update(ClaudeProfile(slug: "locked", restrictsFolders: true))
            // A picked color: the locked pane shows it ringed in the Color row, and its avatar takes it.
            check("a picked color is saved", store.setColor("locked", "#12B5C9")
                  && store.profile("locked")?.colorHex == "#12B5C9", "locked → #12B5C9")
            for dark in [true, false] {
                await draw("new-profile-sheet", NewProfileSheet(existing: ["team"]) { _, _ in nil },
                           NSSize(width: 420, height: 420), dark: dark)
            }

            var onTeam = AgentSession(callsign: "worker", cwd: work.path + "/app", gitBranch: "feature/ABC-1")
            onTeam.claudeProfile = "team"
            let onDefault = AgentSession(callsign: "worker", cwd: "/tmp", gitBranch: "main")
            for dark in [true, false] {
                await draw("profiles-default", pane(nil), NSSize(width: 640, height: 960), dark: dark)
                await draw("profiles-team", pane("team"), NSSize(width: 640, height: 1120), dark: dark)
                await draw("profiles-locked", pane("locked"), NSSize(width: 640, height: 1080), dark: dark)
                await draw("new-form-team-refused", NewTerminalForm(profile: "team", folder: "/tmp")
                    .background(Theme.contentBackground), NSSize(width: 460, height: 460), dark: dark)
                await draw("new-form-personal", NewTerminalForm(profile: "personal", folder: work.path)
                    .background(Theme.contentBackground), NSSize(width: 460, height: 440), dark: dark)
                for (name, s) in [("statusbar-team", onTeam), ("statusbar-default", onDefault)] {
                    await draw(name, StatusBar(session: s, conversation: Conversation(), confirmingMerge: .constant(false))
                        .frame(width: 640), NSSize(width: 640, height: 40), dark: dark)
                }
            }

            // The sidebar dot: tabs on team and personal carry it in the profile's color, the tab
            // on the default login carries none. Expanded rows (one selected) and the rail.
            var onPersonal = AgentSession(callsign: "notes", cwd: "/tmp", gitBranch: "main")
            onPersonal.claudeProfile = "personal"
            var namedTeam = onTeam; namedTeam.customName = "phi-lookup"
            var namedDefault = onDefault; namedDefault.customName = "admiral-dev"
            var namedPersonal = onPersonal; namedPersonal.customName = "side-project"
            let tabs = [namedTeam, namedDefault, namedPersonal]
            func sidebar(collapsed: Bool) -> some View {
                VStack(spacing: 0) {
                    ForEach(Array(tabs.enumerated()), id: \.offset) { i, s in
                        SessionRow(session: s, collapsed: collapsed, selected: i == 1)
                    }
                }
                .padding(.vertical, 8)
                .frame(width: collapsed ? 56 : 240)
                .background(Theme.sidebarBackground)
            }
            for dark in [true, false] {
                await draw("sidebar-profile-dot", sidebar(collapsed: false), NSSize(width: 240, height: 124), dark: dark)
                await draw("sidebar-profile-dot-rail", sidebar(collapsed: true), NSSize(width: 56, height: 124), dark: dark)
            }

            // The attention badge: a profile tab and a default tab that need the user (the
            // default one selected), beside a profile tab that does not. Then the Dock tile.
            var askingTeam = namedTeam; askingTeam.needsAttention = true
            var askingDefault = namedDefault; askingDefault.needsAttention = true
            let asking = [askingTeam, askingDefault, namedPersonal]
            func attentionSidebar(collapsed: Bool) -> some View {
                VStack(spacing: 0) {
                    ForEach(Array(asking.enumerated()), id: \.offset) { i, s in
                        SessionRow(session: s, collapsed: collapsed, selected: i == 1)
                    }
                }
                .padding(.vertical, 8)
                .frame(width: collapsed ? 56 : 240)
                .background(Theme.sidebarBackground)
            }
            for dark in [true, false] {
                await draw("sidebar-attention", attentionSidebar(collapsed: false), NSSize(width: 240, height: 124), dark: dark)
                await draw("sidebar-attention-rail", attentionSidebar(collapsed: true), NSSize(width: 56, height: 124), dark: dark)
            }
            await draw("dock-attention", DockAttentionTile(icon: NSApp.applicationIconImage).frame(width: 256, height: 256),
                       NSSize(width: 256, height: 256), dark: true)
            await draw("dock-attention-12",
                       DockAttentionTile(icon: NSApp.applicationIconImage, count: 12).frame(width: 256, height: 256),
                       NSSize(width: 256, height: 256), dark: true)
            await draw("dock-plain", Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 256, height: 256),
                       NSSize(width: 256, height: 256), dark: true)

            // Tab sleep: a sleeping tab (zZ, faded) beside one that needs you and one awake, the
            // panel a sleeping tab shows, and Settings → Sessions with the hours field.
            var sleeping = namedDefault; sleeping.asleep = true
            let sleepRows = [askingTeam, sleeping, namedPersonal]
            func sleepSidebar(collapsed: Bool) -> some View {
                VStack(spacing: 0) {
                    ForEach(Array(sleepRows.enumerated()), id: \.offset) { i, s in
                        SessionRow(session: s, collapsed: collapsed, selected: i == 2)
                    }
                }
                .padding(.vertical, 8)
                .frame(width: collapsed ? 56 : 240)
                .background(Theme.sidebarBackground)
            }
            for dark in [true, false] {
                await draw("sidebar-asleep", sleepSidebar(collapsed: false), NSSize(width: 240, height: 124), dark: dark)
                await draw("sidebar-asleep-rail", sleepSidebar(collapsed: true), NSSize(width: 56, height: 124), dark: dark)
                await draw("asleep-panel", AsleepPanel(session: sleeping) {}, NSSize(width: 640, height: 400), dark: dark)
                await draw("settings-sessions-sleep",
                           SessionLaunchView(store: self.launchOptionsStore, bashRestoreStore: self.bashRestoreStore)
                               .frame(width: 600).background(Theme.surface),
                           NSSize(width: 600, height: 560), dark: dark)
            }

            // Never sleeps: a coffee bean where zZ goes, unfaded; the "!" still wins over it.
            var coffee = namedPersonal; coffee.neverSleeps = true
            var coffeeAsking = askingTeam; coffeeAsking.neverSleeps = true
            check("a never-sleeps tab wears the coffee bean", TabBadge(session: coffee) == .neverSleeps,
                  "\(String(describing: TabBadge(session: coffee)))")
            check("the ! outranks the coffee bean", TabBadge(session: coffeeAsking) == .attention,
                  "\(String(describing: TabBadge(session: coffeeAsking)))")
            let coffeeRows = [sleeping, coffee, coffeeAsking]
            func coffeeSidebar(collapsed: Bool) -> some View {
                VStack(spacing: 0) {
                    ForEach(Array(coffeeRows.enumerated()), id: \.offset) { i, s in
                        SessionRow(session: s, collapsed: collapsed, selected: i == 1)
                    }
                }
                .padding(.vertical, 8)
                .frame(width: collapsed ? 56 : 240)
                .background(Theme.sidebarBackground)
            }
            for dark in [true, false] {
                await draw("sidebar-never-sleeps", coffeeSidebar(collapsed: false), NSSize(width: 240, height: 124), dark: dark)
                await draw("sidebar-never-sleeps-rail", coffeeSidebar(collapsed: true), NSSize(width: 56, height: 124), dark: dark)
            }

            // team marked as used when none is chosen: Settings says so, and the New form opened
            // on one of its folders preselects it with no pick.
            store.setFallback("team")
            for dark in [true, false] {
                await draw("profiles-team-fallback", pane("team"), NSSize(width: 640, height: 1240), dark: dark)
                await draw("new-form-fallback", NewTerminalForm(folder: work.path)
                    .background(Theme.contentBackground), NSSize(width: 460, height: 440), dark: dark)
            }
            check("profile_list marks the fallback",
                  self.bridge.listProfiles().message.contains("team [used when no profile is given]"), "team")
            store.setFallback(nil)

            // The New form's create path, with a profile picked: the tab runs under it.
            let before = Set(self.sessions.sessions.map(\.id))
            self.newSessionMode = .claudeCode
            self.newSession(name: "probe-team", cwd: work.path, claudeProfile: "team")
            let made = self.sessions.sessions.first { !before.contains($0.id) }
            check("New form launches the tab under the picked profile", made?.claudeProfile == "team",
                  "claudeProfile=\(made?.claudeProfile ?? "nil")")
            check("its config dir is the profile's", made.map { self.sessions.claudeHome(for: $0).lastPathComponent }
                  == ".claude-team", made.map { self.sessions.claudeHome(for: $0).path } ?? "no tab")

            // The live Dock tile follows the tabs: one flagged → the badge view, none → the plain icon.
            func tile() -> String { String(describing: NSApp.dockTile.contentView.map { type(of: $0) }) }
            if let id = made?.id {
                self.sessions.raiseAttention(id)
                try? await Task.sleep(nanoseconds: 200_000_000)
                check("Dock tile badged while a tab needs you",
                      NSApp.dockTile.contentView is NSHostingView<DockAttentionTile>, tile())
                self.sessions.selectedID = id
                try? await Task.sleep(nanoseconds: 200_000_000)
                check("Dock tile plain once attended", NSApp.dockTile.contentView == nil, tile())
                // A notice (went idle, finished) badges too, and ends when Admiral comes back to the front.
                self.sessions.raiseNotice(id)
                try? await Task.sleep(nanoseconds: 200_000_000)
                check("Dock tile badged by a notice",
                      NSApp.dockTile.contentView is NSHostingView<DockAttentionTile>, tile())
                NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: NSApp)
                try? await Task.sleep(nanoseconds: 200_000_000)
                check("Dock tile plain once Admiral is in front of that tab", NSApp.dockTile.contentView == nil, tile())
            } else {
                check("Dock tile follows the tabs", false, "no tab to flag")
            }

            // Sleep and Awake on the live tab: its process goes and comes back at the same id.
            var awakeID = made?.id
            if let made, let sid = made.claudeSessionID {
                self.sessions.selectedID = nil
                self.sessions.sleepIdleTabs(now: Date().addingTimeInterval(
                    TabSleepPolicy.threshold(hours: Double(self.tabSleepHours)) + 1))
                let slept = self.sessions.sessions.first { $0.id == made.id }
                check("an inactive tab sleeps", slept?.asleep == true && self.sessions.handle(for: made.id) == nil,
                      "asleep=\(slept?.asleep ?? false) process=\(self.sessions.handle(for: made.id) != nil)")
                self.awake(made.id)
                let woke = self.sessions.sessions.first { $0.claudeSessionID == sid }
                awakeID = woke?.id
                check("Awake relaunches the same session", woke?.asleep == false
                      && woke.map { self.sessions.handle(for: $0.id) != nil } == true,
                      "asleep=\(woke?.asleep.description ?? "gone") sid=\(sid)")
            }
            let refusedBefore = self.sessions.sessions.count
            self.newSession(name: "probe-refused", cwd: "/tmp", claudeProfile: "team")
            check("a folder outside the profile's list opens no tab", self.sessions.sessions.count == refusedBefore,
                  "\(self.sessions.sessions.count) tabs")
            if let awakeID { self.sessions.delete(awakeID) }

            check("account read from the profile's own config",
                  ClaudeProfiles.account(slug: "team", defaultHome: home)?.email == "me@team.example", "team")
            check("a fresh profile reads as not signed in",
                  ClaudeProfiles.account(slug: "personal", defaultHome: home) == nil, "personal")

            // The bridge's read-only list reads the same profiles Settings shows.
            let listed = self.bridge.listProfiles().message
            check("profile_list carries each description",
                  listed.contains("team — me@team.example (Example Team)")
                  && listed.contains("use: Work repos — the company Team plan")
                  && listed.contains("use: Side projects on my own Pro plan"),
                  listed.replacingOccurrences(of: "\n", with: " | "))

            // Settings → Workspaces and the New form's Workspace menu (WorkspacesProbe.swift).
            await self.drawWorkspaces(home: home, dir: dir, check: check)

            // The weekly-usage pills at the status bar's right end, per profile (UsageProbe.swift).
            await self.drawUsagePills(home: home, dir: dir, check: check) { name, view, size, dark, inspect in
                let file = name + (dark ? "" : "-light") + ".png"
                let ok = await self.renderOffscreen(view, size: size, dark: dark, to: dir + "/" + file, inspect: inspect)
                check("\(name) drawn\(dark ? "" : " (light)")", ok, file)
            }
            finish()
        }
    }
}
