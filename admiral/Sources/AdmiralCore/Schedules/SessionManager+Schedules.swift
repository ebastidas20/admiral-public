import Foundation

extension SessionManager: ScheduleBackend {
    /// A NEW tab for a run, named after its schedule: claude in a PTY, or an ACP tab on the
    /// schedule's agent (`commissionACP`, which applies the agent's starting options). The schema
    /// is stored before the first prompt can arrive, keyed by the session id the tab launched
    /// with, so the prompt hook (in-process on ACP, `AcpHookAdapter`) arms the output slot for
    /// that very turn.
    public func openRunTab(name: String, cwd: String, scratch: Bool, target: ScheduleRunTarget,
                           outputSchema: JSONValue?) -> Result<ScheduleTab, ScheduleLaunchError> {
        let session: AgentSession
        switch target {
        case let .claude(provider, model, effort, profile):
            let resolved: CCSwitchProvider?
            switch CCSwitchCatalog.resolve(provider, from: providerCatalog) {
            case let .success(match): resolved = match
            case let .failure(error): return .failure(error)
            }
            // A schedule saved with no profile runs under the marked fallback (when it allows this
            // folder) as it stands at run time; "default" pins the ~/.claude login.
            let profile = ClaudeProfiles.resolve(profile, cwd: cwd, among: claudeProfileStore?.all() ?? [])
            // Say why, rather than "no claude session", when the profile's folder rule refuses it.
            if let profile, let refusal = claudeProfileStore?.profile(profile)?.refusal(cwd: cwd) {
                return .failure(ScheduleLaunchError(message: refusal))
            }
            session = commission(callsign: name, cwd: cwd, scratch: scratch, provider: resolved,
                                 model: model, effort: effort, claudeProfile: profile)
        case let .agent(agent):
            // An agent answers a schema only through the bridge's `set_structured_output`, which
            // it reaches only while the session bridge listens: refuse a turn that cannot succeed.
            if outputSchema != nil, !sessionBridgeRunning() {
                return .failure(ScheduleLaunchError(message: Self.schemaNeedsBridge))
            }
            session = commissionACP(agent: agent, callsign: name, cwd: cwd, scratch: scratch)
            // A launch that threw opens the tab dead, with the reason: a run has no use for it.
            if let error = session.connectError {
                delete(session.id)
                return .failure(ScheduleLaunchError(message: error))
            }
        }
        guard let sid = session.claudeSessionID else {
            delete(session.id)
            return .failure(ScheduleLaunchError(message: "the tab started no claude session"))
        }
        if let outputSchema, let problems = OutputSchemaStore.set(outputSchema, base: supportDir, session: sid) {
            delete(session.id)
            return .failure(ScheduleLaunchError(message: "output schema: " + problems.joined(separator: "; ")))
        }
        return .success(ScheduleTab(id: session.id, name: session.displayTitle, sessionID: sid,
                                    scratch: session.scratch, busy: false))
    }

    nonisolated static let schemaNeedsBridge =
        "an output schema needs Admiral's session bridge (:4142), which is not running"

    public func tabs(named name: String) -> [ScheduleTab] {
        sessions.filter { $0.displayTitle == name }.map {
            ScheduleTab(id: $0.id, name: $0.displayTitle, sessionID: $0.claudeSessionID,
                        scratch: $0.scratch, busy: $0.status == .busy)
        }
    }

    public func closeTab(_ id: UUID) { delete(id) }

    /// Where a session's transcript lives, whether its tab is still open or not.
    public func transcriptPath(sessionID: String, cwd: String) -> String {
        claudeHome.appendingPathComponent("projects")
            .appendingPathComponent(TranscriptLocator.encodeProjectDir(cwd))
            .appendingPathComponent("\(sessionID).jsonl").path
    }

    /// Where an agent session's transcript lives: the mirror, whether its tab is open or not.
    public func mirrorPath(sessionID: String) -> String {
        TranscriptMirror.url(base: supportDir, session: sessionID).path
    }
}
