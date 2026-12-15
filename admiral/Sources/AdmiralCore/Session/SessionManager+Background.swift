import Foundation

/// A tab's subagents and background commands, into `AgentSession.backgroundWork`: an ACP tab's
/// from its agent's updates (`acpTrackBackground`), a PTY tab's from its transcript
/// (`refreshBackgroundWork`). Which one a tab gets follows from where its updates come from; no
/// reader asks the backend. A producer publishes only when it reports a change.
extension SessionManager {
    /// One ACP update into the tab's tracker.
    func acpTrackBackground(_ id: UUID, _ event: AcpUpdate) {
        // A late update for a tab already closed must not bring its tracker back.
        guard sessions.contains(where: { $0.id == id }) else { return }
        guard acpBackground[id, default: AcpBackgroundTracker()].apply(event) else { return }
        acpScheduleBackgroundPublish(id)
    }

    /// Updates on a subagent's own session (AIR): that subagent row's activity, and the tab's
    /// activity stamp — a subagent working is the tab working, so the idle reaper keeps a scratch
    /// tab while one runs (before AIR its calls came on the tab's session and stamped it there).
    /// Nothing else on the tab: no timeline, mirror or live output.
    func acpTrackChild(_ id: UUID, _ session: String, _ events: [AcpUpdate]) {
        guard sessions.contains(where: { $0.id == id }) else { return }
        update(id) { $0.lastActivityAt = Date() }
        var changed = false
        for event in events {
            changed = acpBackground[id, default: AcpBackgroundTracker()].applyChild(session, event) || changed
        }
        if changed { acpScheduleBackgroundPublish(id) }
    }

    /// The turn ended (a cancel included) under the tab's foreground subagents: they end `stopped`.
    func acpAbortBackground(_ id: UUID) {
        guard acpBackground[id]?.abort(now: Date()) == true else { return }
        acpScheduleBackgroundPublish(id)
    }

    /// Publishes the tracker's rows once per flush window, like live output: a busy subagent
    /// sends many calls a second.
    private func acpScheduleBackgroundPublish(_ id: UUID) {
        guard acpBackgroundFlushScheduled.insert(id).inserted else { return }
        acpLiveFlushScheduler { [weak self] in
            guard let self else { return }
            self.acpBackgroundFlushScheduled.remove(id)
            let items = self.acpBackground[id]?.items ?? []
            guard self.sessions.first(where: { $0.id == id })?.backgroundWork != items else { return }
            self.update(id) { $0.backgroundWork = items }
        }
    }

    /// Nothing the ACP tab started still runs: its session (re)started — a load's replay is
    /// history — or its agent is gone. The tracker goes with it, rows and all.
    func acpResetBackground(_ id: UUID) {
        acpBackground[id] = nil
        guard sessions.first(where: { $0.id == id })?.backgroundWork.isEmpty == false else { return }
        update(id) { $0.backgroundWork = [] }
    }

    /// The tick for a tab's background work (and a PTY tab's context). ACP: lingering rows go.
    /// PTY: the transcript is read from where the last read stopped — off the main thread, one read
    /// in flight per tab, and cheap when nothing was appended — and lingering rows go. A new
    /// transcript file (a resume that moved it) starts over. Rows its claude can no longer be
    /// running — started before the process was spawned, or open once it exited — end `stopped`.
    /// Publishes only when something changed.
    public func refreshBackgroundWork(_ id: UUID, now: Date = Date()) {
        guard let session = sessions.first(where: { $0.id == id }) else { return }
        guard !session.backend.isACP else {
            if acpBackground[id]?.prune(now: now) == true { acpScheduleBackgroundPublish(id) }
            return
        }
        guard let path = session.transcriptPath, !backgroundRefreshingIDs.contains(id) else { return }
        let known = transcriptBackground[id].flatMap { $0.transcriptPath == path ? $0 : nil }
        let start = known ?? TranscriptBackgroundFolder(transcriptPath: path)
        let isNew = known == nil
        // Work started before this claude process began, or still open once it exited, died with it.
        let diedBefore: Date? = session.status == .shell ? .distantFuture : session.spawnedAt
        backgroundRefreshingIDs.insert(id)
        Task.detached(priority: .utility) { [weak self] in
            var folder = start
            let read = folder.read(path: path)
            let stopped = diedBefore.map { folder.stopOpen(startedBefore: $0, now: now) } ?? false
            let pruned = folder.prune(now: now)
            let changed = isNew || read || stopped || pruned
            await MainActor.run {
                guard let self else { return }
                self.backgroundRefreshingIDs.remove(id)
                // The tab closed while the read ran: its state must not come back.
                guard self.sessions.contains(where: { $0.id == id }) else { return }
                self.transcriptBackground[id] = folder
                let current = self.sessions.first(where: { $0.id == id })
                // The context comes from the same read: its last request (a new reading only when a
                // request was appended, since each carries its own time).
                let newContext = current?.contextUsage != folder.context
                guard newContext || (changed && current?.backgroundWork != folder.items) else { return }
                self.update(id) {
                    $0.backgroundWork = folder.items
                    $0.contextUsage = folder.context
                }
            }
        }
    }

    /// Hide a row (work whose end its agent never reports). An ACP row's state goes with it.
    public func dismissBackgroundItem(_ tab: UUID, id: String) {
        acpBackground[tab]?.dismiss(id)
        let items = acpBackground[tab]?.items
        update(tab) {
            $0.backgroundDismissed.insert(id)
            if let items { $0.backgroundWork = items }
        }
    }

    nonisolated static let backgroundTailBytes = 8192

    /// What a row opens on, read when it opens: a subagent's calls, or a command's output tail.
    public func backgroundActivity(_ tab: UUID, item: BackgroundItem) async -> BackgroundActivity {
        switch item.activity {
        case .agentCalls:
            return .calls(Array((acpBackground[tab]?.children[item.id] ?? []).reversed()))
        case let .sidechain(dir, agentID):
            let id = item.id
            let entries = await Task.detached(priority: .userInitiated) { () -> [ActivityEntry]? in
                SubagentTranscript.path(in: dir, agentID: agentID, toolUseID: id)
                    .map { ChatActivity.read(transcriptPath: $0) }
            }.value
            return entries.map(BackgroundActivity.calls) ?? .unavailable("Its transcript is not written yet.")
        case let .macFile(path):
            let tail = await Task.detached(priority: .userInitiated) { Self.tail(of: path) }.value
            return tail.map(BackgroundActivity.output) ?? .unavailable("The output file is gone: \(path)")
        case let .agentFile(path):
            guard let session = sessions.first(where: { $0.id == tab }), let runner = acpRunner(for: session) else {
                return .unavailable("The output is in the agent's environment, and this agent has no Exec command.")
            }
            let out = await Task.detached(priority: .userInitiated) {
                runner.run(["tail", "-c", "\(Self.backgroundTailBytes)", path], cwd: nil, timeout: 5)
            }.value
            guard let out, out.code == 0 else {
                return .unavailable("Could not read \(path) in the agent's environment.")
            }
            return .output(out.stdout)
        case .none:
            return .unavailable(item.detail.map { "No output to show. It runs: \($0)" } ?? "No output to show.")
        }
    }

    /// The last `backgroundTailBytes` of a file on this Mac, or nil when it can't be read.
    nonisolated static func tail(of path: String) -> String? {
        guard let handle = FileHandle(forReadingAtPath: path) else { return nil }
        defer { try? handle.close() }
        let size = (try? handle.seekToEnd()) ?? 0
        try? handle.seek(toOffset: size > UInt64(backgroundTailBytes) ? size - UInt64(backgroundTailBytes) : 0)
        return (try? handle.readToEnd()).map { String(decoding: $0, as: UTF8.self) }
    }
}
