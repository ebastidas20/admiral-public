import Foundation

/// What launch-time restore does with one saved record. Decided here, in Core, so the app's
/// restore loop only acts on it — and so the order of the checks is under test: an ACP record
/// is decided before the Mac folder check, because its cwd is a path as the AGENT sees it,
/// which for an agent running elsewhere is normally absent on this Mac.
public enum RestorePlan: Equatable {
    /// Reopen on that agent with `.restore(acpSessionID:)`.
    case acp(agent: AcpAgentConfig, acpSessionID: String)
    /// Reopen in a PTY; `resume` when claude has a transcript for the id (never for bash).
    case pty(resume: Bool)
    /// Leave it closed (the record stays, so it comes back once the cause is fixed).
    case skip(reason: String)
}

/// ACP tabs: an agent spoken to over JSON-RPC instead of a claude in a PTY. The tab's kind is
/// decided once, here, by which driver it gets (`AcpSessionController`); every input funnel
/// then routes through that driver like any other tab's.
///
/// All Admiral state (appearance, goals, chat ledger, footprint, mirror, log, restore record)
/// stays keyed by the tab's LOCAL `claudeSessionID`; `acpSessionID` is only ever sent to the agent.
extension SessionManager {
    /// `<base>/acp/<session>.log`: the agent's stderr, the connection's stray lines, and
    /// Admiral's notes on the tab (a failed handshake, input that never went out).
    nonisolated public static func acpLogURL(base: URL, session: String) -> URL {
        AcpLog.url(base: base, session: session)
    }

    /// A configured agent by name (case-insensitive, like `AcpAgentStore.agent(named:)`).
    func acpAgent(named name: String) -> AcpAgentConfig? {
        acpAgents().first { $0.name.caseInsensitiveCompare(name) == .orderedSame }
    }

    /// An ACP tab's controller — the one place a driver is asked what kind it is (like
    /// `handle(for:)` for a PTY), for the agent's negotiated capabilities.
    func acpController(for id: UUID) -> AcpSessionController? { drivers[id] as? AcpSessionController }

    /// Open an ACP tab on `agent`, synchronously: the tab exists at once (status `.unknown`),
    /// the handshake runs in a `Task`, and the controller pushes status from then on.
    ///
    /// - `cwd`: the folder as the agent sees it; nil = the agent's default.
    /// - `start`: a new agent session, a restore (`session/resume`, else `session/load`) or a fork.
    /// - `sessionID`: the local id to reuse (restore / reload / fork); nil = a fresh one.
    ///
    /// The restore record is written once the agent names its session (`sessionStarted`), not
    /// here — until then there is nothing to resume. A launch that throws (the command is not
    /// there) still opens the tab, dead (`.shell`), with the reason in its ACP log.
    @discardableResult
    public func commissionACP(
        agent: AcpAgentConfig, callsign: String, cwd: String? = nil,
        start: AcpSessionController.Start = .new, scratch: Bool = false,
        sessionID: String? = nil, teamName: String? = nil
    ) -> AgentSession {
        let cwd = cwd ?? agent.cwd
        let sessionID = sessionID ?? UUID().uuidString.lowercased()
        let mirrorURL = TranscriptMirror.url(base: supportDir, session: sessionID)
        let logURL = Self.acpLogURL(base: supportDir, session: sessionID)
        let appearance = appearanceStore.appearance(forSession: sessionID)
        let label = teamName?.trimmingCharacters(in: .whitespaces)
        var session = AgentSession(
            callsign: Self.resolvedCallsign(callsign, cwd: cwd), agentType: .acp(agentName: agent.name),
            cwd: cwd, teamName: (label?.isEmpty ?? true) ? nil : label,
            claudeSessionID: sessionID, spawnedAt: Date(), transcriptPath: mirrorURL.path,
            status: .unknown, customName: appearance.name, avatarColorHex: appearance.colorHex,
            avatarSymbol: appearance.symbol, scratch: scratch)
        session.backend = .acp(agentName: agent.name)
        if case let .restore(acpSessionID) = start { session.acpSessionID = acpSessionID }
        session.touchedRepos = touchedReposStore.repos(forSession: sessionID)
        let id = session.id

        var config = agent
        config.cwd = cwd
        // This launch's stretch of the log (it accumulates across reloads), for the failure reason.
        let logStart = AcpLog.size(logURL)
        var controller: AcpSessionController?
        do {
            let transport = try acpTransportFactory(config, logURL)
            let connection = JSONRPCConnection(
                transport: transport, traceTraffic: true, log: { AcpLog.append($0, to: logURL) })
            let box = WeakController()
            let hooks = AcpHookAdapter(
                base: supportDir, token: session.token, sessionID: sessionID, cwd: cwd,
                runner: acpRunnerFactory(agent),
                transcriptPath: mirrorURL.path)
            let made = AcpSessionController(
                config: config, connection: connection,
                mirror: TranscriptMirror(url: mirrorURL, sessionID: sessionID, cwd: cwd),
                mcpServer: sessionBridgeRunning()
                    ? AcpMCPServer.sessionBridge(agent: agent, token: session.token) : nil,
                hooks: hooks,
                events: acpEvents(
                    id, agentID: agent.id, controller: box, logURL: logURL, logStart: logStart,
                    command: config.failureCommand),
                // `session/load` replays the whole history. The mirror already holds it (same
                // local id, same file), so the replay is dropped — unless the file is gone, in
                // which case the replay is what rebuilds the Chat history.
                replayIntoMirror: !FileManager.default.fileExists(atPath: mirrorURL.path))
            box.value = made
            controller = made
        } catch {
            AcpLog.append("acp: could not launch \(agent.name): \(error)", to: logURL)
            session.status = .shell
            session.connectError = "could not launch \(agent.name): \(error)"
        }

        install(session, driver: controller)
        if let controller { Task { await controller.start(start) } }
        return session
    }

    /// The controller's events, into this tab. Weak both ways: the manager owns the controller
    /// (through `drivers`), and the controller owns these closures.
    private func acpEvents(
        _ id: UUID, agentID: UUID, controller: WeakController, logURL: URL, logStart: UInt64, command: String
    ) -> AcpSessionController.Events {
        AcpSessionController.Events(
            status: { [weak self] status in
                self?.applyStatus(status, to: id)
                // Idle (any way a turn ends, errors included) or dead: nothing of the turn still runs.
                if status != .busy { self?.acpClearLiveOutput(id) }
                // Dead: nothing it started runs. Idle (a cancel included): a foreground call that
                // never completed never will.
                if status == .shell { self?.acpResetBackground(id) } else if status != .busy {
                    self?.acpAbortBackground(id)
                }
            },
            phase: { [weak self] phase in
                self?.acpPhaseChanged(
                    id, phase, controller: controller.value, logURL: logURL, logStart: logStart, command: command)
            },
            sessionStarted: { [weak self] acpSessionID, caps, options in
                // An answer without options (resume/load may omit them) must not wipe the catalog.
                if !options.isEmpty { self?.acpOptionCatalog?.save(options, agentID: agentID) }
                self?.acpSessionStarted(id, acpSessionID, capabilities: caps)
            },
            settledIdle: { [weak self] in self?.acpSettledIdle(id) },
            followUpSent: { [weak self] text in self?.acpFollowUpSent(id, text) },
            permissionRequested: { [weak self] title in self?.acpNeedsUser(id, .permission(title)) },
            question: { [weak self] questions in self?.acpNeedsUser(id, .question(questions)) },
            requestResolved: { [weak self] in self?.acpRequestsResolved(id) },
            queueChanged: { [weak self] queued in self?.update(id) { $0.acpQueued = queued } },
            update: { [weak self] event, replayed in self?.acpUpdate(id, event, replayed: replayed) },
            onChildUpdate: { [weak self] session, events in self?.acpTrackChild(id, session, events) },
            configOptionsChanged: { [weak self] options in self?.update(id) { $0.acpConfigOptions = options } },
            log: { AcpLog.append($0, to: logURL) })
    }

    /// One of the agent's updates, into the tab: its activity stamp, its slash commands, and its
    /// running commands' live output.
    ///
    /// Output never publishes on its own: it is buffered and published — with the activity stamp —
    /// by one flush per `acpLiveFlushScheduler` window, so a chatty command costs at most five
    /// publishes a second. That includes the bare `tool_call_update` each chunk rides on, which
    /// carries nothing else.
    func acpUpdate(_ id: UUID, _ event: AcpUpdate, replayed: Bool = false) {
        if case var .usage(context, weekly) = event {
            // Stamped as it arrives, so the hover can say "as of"; a replay's has no time of its own.
            let now = Date()
            context.asOf = replayed ? .distantPast : now
            let stored = sessions.first(where: { $0.id == id })?.contextUsage
            if !Self.contextIsCurrent(stored, given: context, replayed: replayed, now: now) {
                update(id) { $0.contextUsage = context }
            }
            // A replay's rate limit is history. The agent passes a reading on only when Claude Code
            // emits a rate-limit event, which can be rare; the pills hide once it is stale.
            if !replayed, let weekly,
               case let .acp(agentName)? = sessions.first(where: { $0.id == id })?.backend {
                agentUsage[agentName] = ProfileUsage(
                    eligible: true, usage: weekly, readAt: Date(), agentName: agentName)
            }
            return
        }
        // A `session/load` replay is history: it may restore the slash commands, and nothing else —
        // no background row (whatever it launched ended long ago), no activity, no live output.
        if replayed {
            if case .availableCommands(let commands) = event { update(id) { $0.acpCommands = commands } }
            return
        }
        acpTrackBackground(id, event)
        let closed: String?
        switch event {
        case .claudeTool:
            return    // what a call is: nothing on the tab changes for it
        case let .terminalOutput(call, data):
            guard acpLiveClosed[id]?.contains(call) != true else { return }
            acpLivePending[id, default: [:]][call, default: ""] += data
            if acpLiveFlushScheduled.insert(id).inserted {
                acpLiveFlushScheduler { [weak self] in self?.acpFlushLiveOutput(id) }
            }
            return
        case .toolCallUpdate(_, nil, nil, _, nil, []):
            return
        case let .toolCall(call, _, _, status, _, _), let .toolCallUpdate(call, status, _, _, _, _):
            closed = status == "completed" || status == "failed" ? call : nil
        default:
            closed = nil
        }
        // A compaction that completed: the hover says when, for a while. A replay's is history.
        let compacted = event == .compaction(status: "completed", error: nil)
        if let closed {
            acpLivePending[id]?[closed] = nil
            acpLiveClosed[id, default: []].insert(closed)
        }
        update(id) {
            touchActivity(&$0)
            if case .availableCommands(let commands) = event { $0.acpCommands = commands }
            if let closed { $0.acpLiveOutput[closed] = nil }
            if compacted { $0.lastCompactionAt = Date() }
        }
    }

    /// One agent update into a tab through the same path a live agent's take (`acpUpdate`), for a
    /// probe or test that drives tabs without an agent. Nothing else calls it.
    public func injectACPUpdate(_ id: UUID, _ event: AcpUpdate) { acpUpdate(id, event) }

    /// The stored reading already says what `reading` says: the same numbers, and — for a live
    /// reading — a time under `contextRestamp` old. Then nothing publishes: an agent reports usage
    /// after every model query, and the "as of" in the hover only needs to move once a minute.
    nonisolated static func contextIsCurrent(_ stored: ContextUsage?, given reading: ContextUsage, replayed: Bool,
                                             now: Date) -> Bool {
        guard let stored, stored.sameReading(reading) else { return false }
        return replayed || now.timeIntervalSince(stored.asOf) < contextRestamp
    }

    nonisolated static let contextRestamp: TimeInterval = 60

    /// Publishes the output buffered since the last flush, each call kept to its last 8 KB.
    func acpFlushLiveOutput(_ id: UUID) {
        acpLiveFlushScheduled.remove(id)
        guard let pending = acpLivePending.removeValue(forKey: id), !pending.isEmpty else { return }
        update(id) { session in
            touchActivity(&session)
            for (call, data) in pending {
                let joined = (session.acpLiveOutput[call] ?? "") + data
                session.acpLiveOutput[call] = joined.utf8Tail(Self.acpLiveOutputCap)
            }
        }
    }

    nonisolated static let acpLiveOutputCap = 8 * 1024

    /// Stamps an ACP tab's activity, at most once per `activityStampInterval`: a busy agent sends
    /// many updates a second, and a stamp on each one republished the tab (and redrew the window)
    /// on each. The readers of `lastActivityAt` all count minutes or seconds: the scratch reaper
    /// (`IdleReapPolicy`, 30 min by default), tab sleep (`TabSleepPolicy`, hours) and the bridge
    /// roster's `last_activity=Ns_ago`. A stamp up to 5 s old changes none of them.
    func touchActivity(_ session: inout AgentSession) {
        let now = now()
        if let last = session.lastActivityAt, now.timeIntervalSince(last) < Self.activityStampInterval { return }
        session.lastActivityAt = now
    }

    nonisolated static let activityStampInterval: TimeInterval = 5

    /// The tab went idle or dead: no command of its turn is still running.
    private func acpClearLiveOutput(_ id: UUID) {
        acpLivePending[id] = nil
        acpLiveClosed[id] = nil
        guard sessions.first(where: { $0.id == id })?.acpLiveOutput.isEmpty == false else { return }
        update(id) { $0.acpLiveOutput = [:] }
    }

    /// The composer's picker: one of an ACP tab's config options to `value`. Nil = done (the tab's
    /// `acpConfigOptions` already shows it); otherwise the text to show, "Could not set <name>: …".
    public func setACPConfigOption(_ tab: UUID, id: String, value: String) async -> String? {
        let name = sessions.first(where: { $0.id == tab })?.acpConfigOptions.first { $0.id == id }?.name ?? id
        guard let controller = acpController(for: tab) else { return "Could not set \(name): the agent is not running" }
        do {
            try await controller.setConfigOption(id: id, value: value)
            return nil
        } catch {
            return "Could not set \(name): \(AcpSessionController.message(error))"
        }
    }

    /// What an ACP agent is blocked on: a permission request or an elicitation.
    enum AcpUserRequest {
        case permission(String)
        case question([AskQuestion])
    }

    /// The agent is blocked on the user: the request goes into the tab's chat ledger — the
    /// same `.needs` / `.ask` events a PTY tab's hooks write, so the Chat view draws the same
    /// permission and question cards — and a notification goes out through the one gate.
    /// Nothing here answers it: a permission is never approved on the user's behalf.
    private func acpNeedsUser(_ id: UUID, _ request: AcpUserRequest) {
        guard let session = sessions.first(where: { $0.id == id }), let sid = session.claudeSessionID else { return }
        let event: ChatEvent
        let note: (kind: NotificationKind, suffix: String, body: String)
        switch request {
        case let .permission(title):
            event = ChatEvent(ts: Self.acpChatTimestamp(), kind: .needs, text: title)
            note = (.needsInput, "needs you", title)
        case let .question(questions):
            event = ChatEvent(ts: Self.acpChatTimestamp(), kind: .ask, questions: questions)
            note = (.question, "is asking", questions.first?.question ?? "The agent has a question for you")
        }
        ChatLedger.append(event, base: supportDir, session: sid)
        refreshChat(id)
        if NotificationKind.raisesAttention.contains(note.kind) { raiseAttention(id) }
        postNotification(
            id, note.kind, "@\(session.displayTitle) \(note.suffix)", HookNotification.truncated(note.body))
    }

    /// An `end_turn` that left the tab idle is the ACP moment of claude's `idle_prompt`: the same
    /// "needs you" note, through the one gate, which drops it for the tab being viewed. The
    /// controller fires this only once nothing is sent next (a Stop follow-up or a queued prompt
    /// continues the turn) and never for a cancel, refusal or token limit.
    private func acpSettledIdle(_ id: UUID) {
        guard let session = sessions.first(where: { $0.id == id }) else { return }
        postNotification(id, .needsInput, "@\(session.displayTitle) needs you", "The agent is waiting for you")
    }

    /// A Stop follow-up is Admiral's prompt. An injected prompt is attributed through a marker
    /// (`ChatLedger.markInjected`) that the `UserPromptSubmit` hook turns into a tagged ledger
    /// prompt; a follow-up deliberately skips that hook (it is not a user prompt), so the tagged
    /// prompt that marker would have become is written here directly.
    private func acpFollowUpSent(_ id: UUID, _ text: String) {
        guard let sid = sessions.first(where: { $0.id == id })?.claudeSessionID else { return }
        ChatLedger.append(ChatEvent(ts: Self.acpChatTimestamp(), kind: .prompt, text: text, source: "admiral"),
                          base: supportDir, session: sid)
    }

    /// A chat-ledger timestamp for an ACP event, to the millisecond like the mirror's lines.
    /// The ledger and the mirror are merged by time, so a whole-second stamp would sort a
    /// permission card BEFORE the prompt that led to it — and that prompt would close it.
    nonisolated public static func acpChatTimestamp(_ now: Date = Date()) -> String {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f.string(from: now)
    }

    /// The agent's open requests were answered or cancelled: their cards close.
    private func acpRequestsResolved(_ id: UUID) {
        guard let sid = sessions.first(where: { $0.id == id })?.claudeSessionID else { return }
        ChatLedger.append(ChatEvent(ts: Self.acpChatTimestamp(), kind: .resolved), base: supportDir, session: sid)
        refreshChat(id)
    }

    /// The agent named its session: remember it (and what it negotiated) on the tab, probe its
    /// environment, and — unless scratch — write the restore record, keeping the tab list's
    /// order (the upsert appends).
    private func acpSessionStarted(_ id: UUID, _ acpSessionID: String, capabilities: AcpCapabilities) {
        acpResetBackground(id)
        update(id) {
            $0.acpSessionID = acpSessionID
            $0.connectError = nil
        }
        let hasExec = sessions.first(where: { $0.id == id }).flatMap(acpRunner(for:)) != nil
        let bridgeRunning = acpController(for: id)?.offersBridge == true
        update(id) {
            $0.acpCapabilities = AcpCapabilityRecord(
                negotiated: capabilities, hasExec: hasExec, bridgeRunning: bridgeRunning)
        }
        probeEnvironment(id)
        guard let s = sessions.first(where: { $0.id == id }), !s.scratch else { return }
        persistRecord(of: s)
        openSessionsStore.reorder(sessions.compactMap(\.claudeSessionID))
    }

    /// A failed handshake ends the agent's process and leaves the tab dead; an ended connection
    /// is already dead. Either way the tab records why (`connectError`, with the agent's last
    /// line from this launch and a PATH hint — `AcpLog.failureReason`), and input still queued —
    /// which would otherwise vanish without a word — is written to the tab's ACP log. A failure is reported once: the
    /// `.ended` that follows a `.failed` adds nothing.
    private func acpPhaseChanged(
        _ id: UUID, _ phase: AcpSessionController.Phase, controller: AcpSessionController?,
        logURL: URL, logStart: UInt64, command: String
    ) {
        let state: String
        let reason: String
        switch phase {
        case .connecting, .ready:
            return
        case let .failed(message):
            acpResetBackground(id)
            AcpLog.append("acp: session failed: \(message)", to: logURL)
            state = "failed"
            reason = message
            controller?.terminate()
            applyStatus(.shell, to: id)
        case .ended:
            acpResetBackground(id)
            guard sessions.first(where: { $0.id == id })?.connectError == nil else { return }
            AcpLog.append("acp: agent connection closed", to: logURL)
            state = "ended"
            reason = "the agent exited"
        }
        let message = AcpLog.failureReason(reason, log: logURL, after: logStart, command: command)
        update(id) { $0.connectError = message }
        for text in controller?.queued ?? [] {
            AcpLog.append("acp: not delivered (session \(state)): \(text)", to: logURL)
        }
    }

    /// `git`/`gh`/`gh auth` in the agent's environment, off the main actor (each bounded at
    /// 5 s), into the tab's capability record. No exec = nothing to run: the record stays unprobed.
    private func probeEnvironment(_ id: UUID) {
        guard let session = sessions.first(where: { $0.id == id }),
              let runner = acpRunner(for: session) else { return }
        let cwd = session.cwd
        Task.detached(priority: .utility) { [weak self] in
            let probed = AcpCapabilityRecord.probe(runner: runner, cwd: cwd)
            await MainActor.run {
                self?.update(id) {
                    $0.acpCapabilities?.git = probed.git
                    $0.acpCapabilities?.gh = probed.gh
                    $0.acpCapabilities?.ghAuthed = probed.ghAuthed
                }
            }
        }
    }

    /// How this tab reads git, and how often — decided here, once per tab kind: a PTY tab asks
    /// the Mac every 2 s (as it always has); an ACP tab asks its agent's environment through
    /// exec, every 5 s (each call is a `docker exec`), and only once the probe found git there.
    /// Nil = no git to ask; the branch is left alone rather than read from the wrong machine.
    func gitAccess(for session: AgentSession) -> (runner: CommandRunner, interval: TimeInterval)? {
        guard session.backend.isACP else { return (LocalCommandRunner(), 2) }
        guard session.acpCapabilities?.isEnabled(.branch) == true,
              let runner = acpRunner(for: session) else { return nil }
        return (runner, 5)
    }

    static let acpFilesTTL: TimeInterval = 30
    nonisolated static let acpFilesTimeout: TimeInterval = 15
    nonisolated static let acpFilesCap = 20_000

    /// The files in an ACP tab's cwd, as git sees them (tracked + untracked, ignores applied),
    /// read in the agent's environment through the tab's runner — for the composer's `@` menu.
    /// nil = no runner (the agent has no exec command); not a git repo, or any failure = [].
    /// A successful listing serves every call for `acpFilesTTL` (calls inside it share the run);
    /// a failed one is forgotten, so the next `@` asks again.
    public func acpFiles(_ tab: UUID) async -> [String]? {
        guard let session = sessions.first(where: { $0.id == tab }),
              let runner = acpRunner(for: session) else { return nil }
        if let cached = acpFileLists[tab], Date().timeIntervalSince(cached.at) < Self.acpFilesTTL {
            return await cached.files.value ?? []
        }
        let cwd = session.cwd
        let files = Task.detached(priority: .userInitiated) { () -> [String]? in
            guard let out = runner.run(Self.acpFilesArgv, cwd: cwd, timeout: Self.acpFilesTimeout),
                  out.code == 0 else { return nil }
            return Self.parseLsFiles(out.stdout)
        }
        let at = Date()
        acpFileLists[tab] = (at, files)
        let listed = await files.value
        if listed == nil, acpFileLists[tab]?.at == at { acpFileLists[tab] = nil }
        return listed ?? []
    }

    /// NUL-separated (`-z`): without it git C-quotes a name holding `"` or a control character
    /// even with `core.quotepath=off`.
    nonisolated static let acpFilesArgv = [
        "git", "-c", "core.quotepath=off", "ls-files", "-z", "--cached", "--others", "--exclude-standard",
    ]

    /// `ls-files -z` output → paths, capped; a path holding a control character (newline, tab)
    /// is dropped, so a hostile file name cannot put one into the draft.
    nonisolated static func parseLsFiles(_ stdout: String) -> [String] {
        Array(stdout.split(separator: "\0", omittingEmptySubsequences: true)
            .lazy
            .filter { !$0.unicodeScalars.contains { CharacterSet.controlCharacters.contains($0) } }
            .prefix(acpFilesCap)
            .map(String.init))
    }

    /// The ACP composer's send: the text as typed (what the mirror and UserPromptSubmit see),
    /// plus one `resource_link` per mention — a path relative to the tab's cwd, linked at its
    /// absolute path in the agent's environment. False when the tab is not a live ACP tab.
    @discardableResult
    public func sendACP(_ tab: UUID, text: String, mentions: [String]) -> Bool {
        guard let controller = acpController(for: tab),
              let session = sessions.first(where: { $0.id == tab }) else { return false }
        update(tab) { touchActivity(&$0) }
        let links = mentions.map { AcpResourceLink(path: $0, cwd: session.cwd) }
        return controller.accept(Self.typedText(text), links: links)
    }

    /// The runner into an ACP tab's environment (its agent's exec command, via
    /// `acpRunnerFactory`); nil on a PTY tab, or when the agent has no exec or is gone.
    public func acpRunner(for session: AgentSession) -> CommandRunner? {
        guard case let .acp(agentName) = session.backend else { return nil }
        return acpAgent(named: agentName).flatMap(acpRunnerFactory)
    }

    /// An ACP fork: only when the tab's capability record enables it (the agent advertised
    /// `session/fork`) — the same record the fork menu item reads — else a no-op. The source's
    /// mirror is copied to the fork's, so its Chat starts with the shared history (the agent
    /// replays none on fork).
    func forkACP(_ source: AgentSession, agentName: String) {
        guard let sourceACP = source.acpSessionID,
              source.acpCapabilities?.isEnabled(.fork) == true,
              let sourceSID = source.claudeSessionID,
              let agent = acpAgent(named: agentName) else { return }
        let newID = UUID().uuidString.lowercased()
        try? FileManager.default.copyItem(
            at: TranscriptMirror.url(base: supportDir, session: sourceSID),
            to: TranscriptMirror.url(base: supportDir, session: newID))
        let fork = commissionACP(
            agent: agent, callsign: source.callsign, cwd: source.cwd,
            start: .fork(acpSessionID: sourceACP), sessionID: newID, teamName: source.teamName)
        settleFork(fork.id, of: source.id, title: source.displayTitle,
                   color: source.avatarColorHex, symbol: source.avatarSymbol)
    }

    // MARK: - Restore

    /// How launch-time restore treats `record`. ACP first — its cwd is the agent's, so the Mac
    /// folder check would drop every container tab; an unknown agent is skipped (and the record
    /// kept, so re-adding the agent brings the tab back).
    public func restorePlan(for record: OpenSessionRecord) -> RestorePlan {
        if let agentName = record.acpAgentName {
            guard let agent = acpAgent(named: agentName) else {
                return .skip(reason: "no ACP agent named \"\(agentName)\" is configured")
            }
            guard let acpSessionID = record.acpSessionID else {
                return .skip(reason: "ACP record for \"\(agentName)\" has no agent session id")
            }
            return .acp(agent: agent, acpSessionID: acpSessionID)
        }
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: record.cwd, isDirectory: &isDir), isDir.boolValue else {
            return .skip(reason: "folder \(record.cwd) is gone")
        }
        guard record.claudeProfile.map({ ClaudeProfiles.isValidSlug($0) }) ?? true else {
            return .skip(reason: "profile \"\(record.claudeProfile ?? "")\" is not a profile name")
        }
        if let slug = record.claudeProfile, let refusal = claudeProfileStore?.profile(slug)?.refusal(cwd: record.cwd) {
            return .skip(reason: refusal)
        }
        return .pty(resume: !record.isBash && hasTranscript(
            sessionID: record.sessionID, cwd: record.cwd, profile: record.claudeProfile))
    }

    /// Reopen a saved ACP tab (a `.acp` restore plan) at its local id.
    @discardableResult
    public func restoreACP(_ record: OpenSessionRecord, agent: AcpAgentConfig, acpSessionID: String) -> AgentSession {
        commissionACP(agent: agent, callsign: record.callsign, cwd: record.cwd,
                      start: .restore(acpSessionID: acpSessionID),
                      sessionID: record.sessionID, teamName: record.teamName)
    }

    // MARK: - Import

    /// The agent's sessions in `agent.cwd` (`session/list`, every page) that no open tab on this
    /// agent already holds. A short-lived connection — initialize, list, terminate — and never
    /// `session/new`, which would create a session just to look. Empty when the agent does not
    /// advertise listing, cannot be launched, or does not answer within 15 s.
    public func importACPSessions(agent: AcpAgentConfig) async -> [(acpSessionID: String, title: String?)] {
        let logURL = Self.acpLogURL(base: supportDir, session: "import-\(agent.id.uuidString.lowercased())")
        let transport: AcpTransport
        do {
            transport = try acpTransportFactory(agent, logURL)
        } catch {
            AcpLog.append("acp: could not launch \(agent.name) to list sessions: \(error)", to: logURL)
            return []
        }
        let connection = JSONRPCConnection(
            transport: transport, traceTraffic: true, log: { AcpLog.append($0, to: logURL) })
        await connection.start()
        // A hung agent must not hang the caller: closing fails every pending request.
        let watchdog = Task {
            try await Task.sleep(nanoseconds: 15_000_000_000)
            await connection.close()
        }
        var found: [(acpSessionID: String, title: String?)] = []
        do {
            let caps = AcpCapabilities(initializeResult: try await connection.request(
                "initialize", params: AcpClient.initializeParams()))
            var cursor: String?
            var pages = 0
            while caps.list, pages < 50 {
                pages += 1
                let page = try await connection.request(
                    "session/list", params: AcpClient.listSessionsParams(cwd: agent.cwd, cursor: cursor))
                for entry in page["sessions"]?.arrayValue ?? [] {
                    guard let id = entry["sessionId"]?.stringValue else { continue }
                    found.append((id, entry["title"]?.stringValue))
                }
                guard let next = page["nextCursor"]?.stringValue, !next.isEmpty else { break }
                cursor = next
            }
        } catch {
            AcpLog.append("acp: listing sessions failed: \(error)", to: logURL)
        }
        watchdog.cancel()
        await connection.close()
        let open = Set(sessions.filter { $0.backend == .acp(agentName: agent.name) }.compactMap(\.acpSessionID))
        return found.filter { !open.contains($0.acpSessionID) }
    }
}

/// The controller an `Events` closure reports for, set once it exists (the events are built
/// before it). Weak: the manager's `drivers` map is the owner.
@MainActor
private final class WeakController {
    weak var value: AcpSessionController?
}
