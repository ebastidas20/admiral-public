import AppKit
import SwiftUI
import AdmiralCore

/// `-probeRunsUI <dir>`: the Schedules sheet with an agent schedule, and the Chat's background strip
/// and its popover for a PTY and an ACP tab, drawn into PNGs from an invented fixture, dark and
/// light, with no process and no agent. Text is read back from the pixels (offscreen SwiftUI nodes
/// don't reach the accessibility tree). Writes `<dir>/proof.txt`, exits 1 on any FAIL.
///
/// It saves the configured agents and two schedules, so it refuses to run without an isolated
/// `ADMIRAL_SUPPORT_DIR` and `ADMIRAL_PROFILE`; it puts the agents back and deletes only its own schedules.
extension AppModel {
    func runRunsUIProbe(dir: String) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            var lines: [String] = []
            func check(_ name: String, _ ok: Bool, _ detail: String) {
                lines.append("\(ok ? "PASS" : "FAIL")  \(name) — \(detail)")
            }
            let savedAgents = self.acpAgentStore.load()
            let scheduleNames = ["nightly-triage", "nightly-claude"]
            @MainActor func finish() -> Never {
                self.acpAgentStore.save(savedAgents)
                for name in scheduleNames { _ = self.scheduler.delete(name: name) }
                let failed = lines.contains { $0.hasPrefix("FAIL") }
                lines.insert("runs-ui: \(failed ? "FAIL" : "PASS")", at: 0)
                try? (lines.joined(separator: "\n") + "\n")
                    .write(toFile: dir + "/proof.txt", atomically: true, encoding: .utf8)
                exit(failed ? 1 : 0)
            }
            try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
            let env = ProcessInfo.processInfo.environment
            let isolated = ["ADMIRAL_SUPPORT_DIR", "ADMIRAL_PROFILE"].allSatisfy { env[$0].map { !$0.isEmpty } == true }
            guard isolated else {
                check("isolated", false, "ADMIRAL_SUPPORT_DIR / ADMIRAL_PROFILE unset; refusing to touch real config")
                finish()
            }
            guard self.sessions.sessions.isEmpty, self.scheduler.overview().isEmpty else {
                check("isolated", false, "tabs or schedules exist; refusing to mix with real ones")
                finish()
            }

            // Fixture: one agent, two schedules, two tabs.
            let box = AcpAgentConfig(
                name: "Container box", launch: AcpCommand(command: "agent-acp"),
                cwd: "/path/in/container", workspace: .elsewhere(exec: nil))
            self.acpAgentStore.save([box])
            let agentResult = self.scheduler.set(ScheduleSpec(
                name: "nightly-triage", cron: "0 2 * * *", prompt: "Triage last night's failures.", agent: box.name))
            let claudeResult = self.scheduler.set(ScheduleSpec(
                name: "nightly-claude", cron: "0 3 * * *", cwd: dir, prompt: "Write the report."))
            guard case let .success(agentSchedule) = agentResult, case let .success(claudeSchedule) = claudeResult
            else {
                check("schedules saved", false, "\(agentResult) / \(claudeResult)")
                finish()
            }

            let listedAgent = self.scheduler.overview().first { $0.schedule.name == "nightly-triage" }?.agentName
            let now = Date()
            func item(_ id: String, _ kind: BackgroundItem.Kind, _ title: String, detail: String? = nil,
                      ago: TimeInterval, reported: Bool, background: Bool = false) -> BackgroundItem {
                BackgroundItem(id: id, kind: kind, title: title, detail: detail,
                               startedAt: now.addingTimeInterval(-ago), endReported: reported, background: background)
            }
            var explore = item("sub-1", .subagent, "Explore the orders API", detail: "Explore", ago: 72, reported: true)
            explore.toolUses = 4
            let tests = item("cmd-1", .command, "Run the tests", detail: "swift test", ago: 20, reported: true,
                             background: true)
            var summarize = item("sub-2", .subagent, "Summarize the logs", ago: 90, reported: true)
            summarize.endedAt = now.addingTimeInterval(-2)
            summarize.outcome = .done
            summarize.tokens = 72_306
            summarize.toolUses = 7
            var old = item("sub-3", .subagent, "old-report", ago: 120, reported: true)
            old.endedAt = now.addingTimeInterval(-60)
            old.outcome = .done

            var scan = item("acp-1", .subagent, "Scan prior work", ago: 720, reported: false, background: true)
            scan.lastActivityAt = now.addingTimeInterval(-20)
            let tail = item("acp-2", .command, "Tail the deploy log", detail: "tail -f deploy.log", ago: 300,
                            reported: false, background: true)
            var watch = item("acp-3", .monitor, "watch-deploy", ago: 600, reported: false, background: true)
            watch.expiresAt = now.addingTimeInterval(-1)
            let hidden = item("acp-4", .command, "Hidden chore", ago: 200, reported: false, background: true)

            let pty = AgentSession(callsign: "pty-tab", cwd: "/path/to/project", status: .idle)
            // The finished row lingers 8 s from its end, so each draw gets its dates fresh.
            @MainActor func freshPTY() -> AgentSession {
                let at = Date()
                var tab = pty
                var finished = summarize
                finished.endedAt = at.addingTimeInterval(-2)
                var gone = old
                gone.endedAt = at.addingTimeInterval(-60)
                tab.backgroundWork = [explore, tests, finished, gone]
                return tab
            }
            var acp = AgentSession(callsign: "acp-tab", agentType: .acp(agentName: box.name),
                                   cwd: "/path/to/project", status: .idle)
            acp.backend = .acp(agentName: box.name)
            acp.backgroundWork = [scan, tail, watch, hidden]
            acp.backgroundDismissed = [hidden.id]
            let quiet = AgentSession(callsign: "quiet-tab", cwd: "/path/to/project", status: .idle)
            for tab in [pty, acp, quiet] { self.sessions.register(tab, handle: nil) }

            let calls = [
                ActivityEntry(id: "c3", ts: "2026-01-01T00:00:03Z", kind: .tool(ChatTool(
                    id: "c3", name: "Bash", title: "swift build", status: .running))),
                ActivityEntry(id: "c2", ts: "2026-01-01T00:00:02Z", kind: .tool(ChatTool(
                    id: "c2", name: "Grep", title: "OrderService", status: .completed))),
                ActivityEntry(id: "c1", ts: "2026-01-01T00:00:01Z", kind: .tool(ChatTool(
                    id: "c1", name: "Read", title: "Sources/Orders/Api.swift", status: .completed))),
            ]

            // Draw: text per (name, theme) is kept for the checks, not overwritten across modes.
            var text: [String: String] = [:]
            @MainActor func draw<V: View>(_ name: String, _ view: V, _ size: NSSize, dark: Bool) async {
                let file = name + (dark ? "" : "-light") + ".png"
                var read = ""
                let ok = await self.renderOffscreen(view, size: size, dark: dark, to: dir + "/" + file) { host in
                    read = MainActor.assumeIsolated { Self.drawnText(host) }
                }
                text[name + (dark ? " (dark)" : " (light)")] = read
                check("\(name) drawn\(dark ? "" : " (light)")", ok, file)
            }
            for dark in [true, false] {
                await draw("editor-agent", ScheduleEditor(schedule: agentSchedule, onSave: { _ in }, onDelete: {})
                    .padding(16).background(Theme.surface), NSSize(width: 680, height: 700), dark: dark)
                await draw("editor-claude", ScheduleEditor(schedule: claudeSchedule, onSave: { _ in }, onDelete: {})
                    .padding(16).background(Theme.surface), NSSize(width: 680, height: 700), dark: dark)
                await draw("sheet", SchedulesWindow(), NSSize(width: 920, height: 600), dark: dark)
                await draw("strip-pty", BackgroundStrip(session: freshPTY()).frame(width: 760).background(Theme.surface),
                           NSSize(width: 760, height: 220), dark: dark)
                await draw("strip-acp", BackgroundStrip(session: acp).frame(width: 760).background(Theme.surface),
                           NSSize(width: 760, height: 220), dark: dark)
                await draw("activity-calls", BackgroundActivityList(item: explore, activity: .calls(calls))
                    .background(Theme.surface),
                           NSSize(width: 440, height: 320), dark: dark)
                await draw("activity-output",
                           BackgroundActivityList(item: tests, activity: .output("Test Suite 'All tests' passed\n"))
                               .background(Theme.surface),
                           NSSize(width: 440, height: 220), dark: dark)
            }

            // Checks, per theme.
            for mode in ["dark", "light"] {
                func read(_ name: String) -> String { text["\(name) (\(mode))"] ?? "" }
                func has(_ name: String, _ needles: String...) -> Bool { needles.allSatisfy { read(name).contains($0) } }
                func hasNone(_ name: String, _ needles: String...) -> Bool {
                    !needles.contains { read(name).contains($0) }
                }
                let agentEditor = read("editor-agent")
                check("the agent editor names the agent and its starting options (\(mode))",
                      has("editor-agent", "Container box", "starting options") && hasNone("editor-agent", "Effort"),
                      agentEditor.replacingOccurrences(of: "\n", with: " | "))
                check("the Claude Code editor keeps its model row (\(mode))", has("editor-claude", "Effort"),
                      read("editor-claude").replacingOccurrences(of: "\n", with: " | "))
                // The list row truncates at 250 pt ("on Cont…"); the selected editor (nightly-claude, which sorts
                // first) has no "on <agent>" of its own, so the text can only come from the list row.
                check("the list says which agent (\(mode))", has("sheet", " on Cont") && listedAgent == "Container box",
                      read("sheet").replacingOccurrences(of: "\n", with: " | "))
                check("the strip lists running work (\(mode))",
                      has("strip-pty", "Explore the orders API", "Run the tests", "4 tool uses")
                          && has("strip-acp", "Scan prior work", "started"),
                      read("strip-pty").replacingOccurrences(of: "\n", with: " | "))
                check("a finished row shows its tokens (\(mode))", has("strip-pty", "72.3k tokens"),
                      read("strip-pty").replacingOccurrences(of: "\n", with: " | "))
                check("a row past its linger is gone (\(mode))", hasNone("strip-pty", "old-report"), mode)
                check("an expired monitor is gone (\(mode))", hasNone("strip-acp", "watch-deploy"), mode)
                check("a dismissed row is not drawn (\(mode))", hasNone("strip-acp", "Hidden chore"), mode)
                check("an ACP row never shows an end or tokens (\(mode))",
                      has("strip-acp", "Tail the deploy log")
                          && hasNone("strip-acp", "tokens", "done", "failed", "stopped"),
                      read("strip-acp").replacingOccurrences(of: "\n", with: " | "))
                check("the popover lists a subagent's calls (\(mode))", has("activity-calls", "Grep"),
                      read("activity-calls").replacingOccurrences(of: "\n", with: " | "))
                check("the popover shows a command's output (\(mode))", has("activity-output", "passed"),
                      read("activity-output").replacingOccurrences(of: "\n", with: " | "))
            }
            let empty = NSHostingView(rootView: BackgroundStrip(session: quiet).environmentObject(self))
            check("no strip without work", empty.fittingSize.height < 1, "height \(empty.fittingSize.height)")
            finish()
        }
    }
}
