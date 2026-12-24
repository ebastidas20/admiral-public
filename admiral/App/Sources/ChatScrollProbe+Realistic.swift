import AppKit
import SwiftUI
import AdmiralCore

/// `-probeChatScroll`'s realistic scenarios: the window as a heavy user has it while they scroll —
/// 24 tabs (21 ACP tabs on one agent, 1 on another, a Claude tab, a Bash tab), two other ACP tabs
/// working, the app's 1 s tick running, and (in one variant) the scrolled tab working too.
///
/// The working tabs stream synthetic agent updates through the live path
/// (`SessionManager.injectACPUpdate`, and the tab's mirror as `AcpSessionController` writes it).
/// The mix and pace come from a real traffic log's counts — message types only, no content:
/// per tool call about 1.8 call updates, 5.6 message chunks, 0.45 usage updates and 0.4 thought
/// chunks, and one subagent or background task every ~20 calls; the mirror of the same session
/// has a line every ~2.5 s (median) while a turn runs. So one step every 2.5 s: a call opened, run
/// with a few lines of output, closed, then a burst of message chunks at ~30 a second.
extension AppModel {
    /// What the realistic scenario seeded: the tab to scroll and the tabs to stream into.
    struct RealisticTabs {
        let main: AgentSession
        let streamers: [AgentSession]
    }

    /// Replaces every tab with the realistic set. `mainSid` names the fixture's mirror.
    func seedRealisticTabs(mainSid: String, selfStreaming: Bool) -> RealisticTabs {
        for old in sessions.sessions { sessions.delete(old.id) }
        let base = sessions.supportDir
        func acp(_ name: String, agent: String, sid: String, busy: Bool, color: String) -> AgentSession {
            var tab = AgentSession(
                callsign: name, agentType: .acp(agentName: agent), cwd: "/path/to/project",
                claudeSessionID: sid, transcriptPath: TranscriptMirror.url(base: base, session: sid).path,
                status: busy ? .busy : .idle, avatarColorHex: color, avatarSymbol: "laptopcomputer")
            tab.backend = .acp(agentName: agent)
            tab.acpSessionID = "acp-\(name)"
            tab.acpConfigOptions = AppModel.probeTabOptions   // the composer's chips, as a real tab has
            return tab
        }
        /// A small mirror of its own, so each tab reads like a conversation.
        func smallMirror(_ sid: String) {
            let mirror = TranscriptMirror(
                url: TranscriptMirror.url(base: base, session: sid), sessionID: sid, cwd: "/path/to/project")
            mirror.userPrompt("Probe: a small task.")
            mirror.apply(.agentMessage("Probe: done with the small task."))
            mirror.endTurn()
        }
        let colors = ["#3FB68B", "#5B8CFF", "#E8912D", "#B36BFF", "#E05A5A", "#3FB0C8"]
        var tabs: [AgentSession] = []
        var streamers: [AgentSession] = []
        for i in 0..<20 {
            let sid = UUID().uuidString.lowercased()
            smallMirror(sid)
            let working = i < 2
            let tab = acp("ppt-\(i + 1)", agent: "PPT", sid: sid, busy: working, color: colors[i % colors.count])
            tabs.append(tab)
            if working { streamers.append(tab) }
        }
        let otherSid = UUID().uuidString.lowercased()
        smallMirror(otherSid)
        tabs.append(acp("other-agent", agent: "Other agent", sid: otherSid, busy: false, color: "#8A8A8A"))
        tabs.append(AgentSession(callsign: "claude-tab", cwd: "/path/to/project", status: .idle,
                                 avatarColorHex: "#D97757", avatarSymbol: "sparkles"))
        tabs.append(AgentSession(callsign: "bash-tab", agentType: bashAgentType, cwd: "/path/to/project",
                                 status: .shell, avatarColorHex: "#6E6E6E", avatarSymbol: "terminal"))
        let main = acp("scroll-me", agent: "PPT", sid: mainSid, busy: selfStreaming, color: "#4C8DFF")
        tabs.append(main)
        if selfStreaming { streamers.append(main) }
        for tab in tabs { sessions.register(tab, handle: nil) }
        sessions.refreshChat(main.id)
        selectTerminal(main.id)
        return RealisticTabs(main: main, streamers: streamers)
    }

    /// Streams into `tabs` until `stop()`, and runs the app's 1 s tick meanwhile.
    final class ProbeStreams {
        private(set) var stopped = false
        var tasks: [Task<Void, Never>] = []
        var timer: Timer?
        func stop() {
            stopped = true
            tasks.forEach { $0.cancel() }
            timer?.invalidate()
        }
    }

    func startProbeStreams(_ tabs: [AgentSession]) -> ProbeStreams {
        let streams = ProbeStreams()
        let base = sessions.supportDir
        for (n, tab) in tabs.enumerated() {
            guard let sid = tab.claudeSessionID else { continue }
            let mirror = TranscriptMirror(
                url: TranscriptMirror.url(base: base, session: sid), sessionID: sid, cwd: tab.cwd)
            streams.tasks.append(Task { @MainActor [weak self] in
                @MainActor func emit(_ event: AcpUpdate) {
                    mirror.apply(event)
                    self?.sessions.injectACPUpdate(tab.id, event)
                }
                func pause(_ seconds: Double) async { try? await Task.sleep(for: .milliseconds(Int(seconds * 1000))) }
                // Offset the tabs so their bursts don't line up.
                await pause(Double(n) * 0.8)
                var step = 0
                while !streams.stopped {
                    step += 1
                    let call = "probe-\(n)-\(step)"
                    let started = Date()
                    emit(.toolCall(id: call, title: "probe step \(step)", kind: "execute", status: "pending",
                                   rawInput: nil, locations: []))
                    await pause(0.3)
                    emit(.toolCallUpdate(id: call, status: "in_progress", content: nil, locations: [],
                                         items: [.terminal(id: call)]))
                    for line in 0..<4 {
                        await pause(0.15)
                        emit(.terminalOutput(toolCallID: call, data: "probe output line \(line)\n"))
                    }
                    emit(.toolCallUpdate(id: call, status: "completed", content: nil, locations: []))
                    if step % 2 == 0 { emit(.agentThought("Probe thinking. ")) }
                    for _ in 0..<6 {
                        await pause(0.033)
                        emit(.agentMessage("probe words "))
                    }
                    if step % 2 == 0 {
                        emit(.usage(context: ContextUsage(used: 100_000 + step * 700, size: 1_000_000, model: "probe"),
                                    weekly: nil))
                        emit(.queryFinished)
                    }
                    if step % 20 == 0 {
                        emit(.asyncTaskStarted(id: "task-\(call)", name: "probe task", taskType: "local_bash",
                                               toolCallID: nil))
                    } else if step % 20 == 5, step > 5 {
                        emit(.asyncTaskState(id: "task-probe-\(n)-\(step - 5)", state: "completed"))
                    }
                    await pause(max(0.1, 2.5 - Date().timeIntervalSince(started)))
                }
            })
        }
        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        RunLoop.main.add(timer, forMode: .common)
        streams.timer = timer
        return streams
    }
}
