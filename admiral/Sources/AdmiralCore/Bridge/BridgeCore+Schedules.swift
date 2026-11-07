import Foundation

/// The `schedule_*` tools: plain-text answers over `SchedulerService`.
extension BridgeCore {
    private static let noScheduler = BridgeResult.failure("schedules are not available in this Admiral")

    public func scheduleList() -> BridgeResult {
        guard let scheduler else { return Self.noScheduler }
        let overviews = scheduler.overview()
        guard !overviews.isEmpty else { return .success("(no schedules)") }
        return .success(overviews.map { o in
            let s = o.schedule
            var head = "\(s.name) — \(o.summary) (\(s.cron))"
            head += s.enabled ? o.next.map { " — next \(scheduler.format($0))" } ?? " — never runs again" : " — paused"
            var facts = ["folder \(s.cwd)", s.scratch ? "scratch tab" : "regular tab"] + scheduler.launchFacts(of: s)
            if s.outputSchema != nil { facts.append("output schema") }
            var lines = [head, "  " + facts.joined(separator: " · ")]
            if let last = o.lastRun {
                lines.append("  last run: \(last.status.rawValue) \(scheduler.format(last.startedAt)) (\(last.trigger.rawValue))")
            }
            return lines.joined(separator: "\n")
        }.joined(separator: "\n"))
    }

    /// What a caller's schedules are held to, decided once. `.ownAgent` for an ACP tab; `.anything` for a
    /// PTY tab, the operator or no caller, who may use any agent or Claude Code; `.refused` for an ACP tab
    /// whose agent is no longer configured, which is refused rather than let through.
    private enum ScheduleScope {
        case anything
        case ownAgent(AcpAgentConfig)
        case refused(BridgeResult)
    }

    private func scheduleScope(ofCaller token: String?) -> ScheduleScope {
        guard let name = acpAgentName(ofCaller: token) else { return .anything }
        guard let agent = manager.acpAgent(named: name) else {
            return .refused(.failure("no ACP agent named \"\(name)\" is configured"))
        }
        return .ownAgent(agent)
    }

    private static func ownAgentOnly(_ agent: AcpAgentConfig) -> BridgeResult {
        .failure("a tab on an ACP agent may manage schedules only on its own agent (\(agent.name)); "
            + "that schedule runs elsewhere")
    }

    /// Why `scope` may not touch `schedule` (one that exists), or nil.
    private func scheduleRefusal(_ scope: ScheduleScope, touching schedule: Schedule?) -> BridgeResult? {
        switch scope {
        case .anything: return nil
        case let .refused(result): return result
        case let .ownAgent(agent):
            guard let schedule, schedule.agentID != agent.id else { return nil }
            return Self.ownAgentOnly(agent)
        }
    }

    private func scheduleRefusal(
        named name: String, fromToken: String?, _ scheduler: SchedulerService
    ) -> BridgeResult? {
        scheduleRefusal(scheduleScope(ofCaller: fromToken), touching: scheduler.schedule(named: name))
    }

    public func scheduleSet(_ given: ScheduleSpec, fromToken: String? = nil) -> BridgeResult {
        guard let scheduler else { return Self.noScheduler }
        var spec = given
        let existing = scheduler.schedule(named: spec.name)
        let scope = scheduleScope(ofCaller: fromToken)
        if let refusal = scheduleRefusal(scope, touching: existing) { return refusal }
        if case let .ownAgent(agent) = scope {
            // Omitted = its own agent; naming another, or Claude Code (empty), is refused.
            if let key = spec.agent?.trimmingCharacters(in: .whitespacesAndNewlines),
               SchedulerService.agent(key, in: [agent]) == nil {
                return Self.ownAgentOnly(agent)
            }
            spec.agent = agent.id.uuidString
        }
        let existed = existing != nil
        switch scheduler.set(spec) {
        case let .failure(problems):
            return .failure("schedule refused: " + problems.problems.joined(separator: "; "))
        case let .success(s):
            let summary = (try? CronExpression(s.cron))?.summary ?? s.cron
            let next = scheduler.nextFires(of: s, count: 3).map(scheduler.format).joined(separator: ", ")
            let runs = s.enabled ? "; next runs: \(next.isEmpty ? "none" : next)" : "; paused"
            return .success("\(existed ? "updated" : "created") schedule \(s.name) — \(summary)\(runs). "
                + "Each run opens a new \(s.scratch ? "scratch " : "")tab @\(s.name) in \(s.cwd)"
                + " (" + scheduler.launchFacts(of: s).joined(separator: ", ") + ").")
        }
    }

    public func scheduleDelete(name: String, fromToken: String? = nil) -> BridgeResult {
        guard let scheduler else { return Self.noScheduler }
        if let refusal = scheduleRefusal(named: name, fromToken: fromToken, scheduler) { return refusal }
        return scheduler.delete(name: name)
            ? .success("deleted schedule \(StationName.sanitize(name)) and its run history")
            : .failure("no schedule named \(name)")
    }

    public func scheduleRun(name: String, fromToken: String? = nil) -> BridgeResult {
        guard let scheduler else { return Self.noScheduler }
        if let refusal = scheduleRefusal(named: name, fromToken: fromToken, scheduler) { return refusal }
        switch scheduler.runNow(name: name) {
        case let .failure(problems):
            return .failure(problems.description)
        case let .success(run):
            switch run.status {
            case .running:
                return .success("started run \(run.id) of \(StationName.sanitize(name)) in tab @\(run.callsign ?? name)"
                    + (run.sessionID.map { " (session \($0))" } ?? "")
                    + " — follow it with schedule_history")
            default:
                return .failure("run \(run.id) \(run.status.rawValue): \(run.note ?? "")")
            }
        }
    }

    public func scheduleHistory(name: String?, runID: String?, limit: Int) -> BridgeResult {
        guard let scheduler else { return Self.noScheduler }
        if let runID, !runID.isEmpty {
            guard let detail = scheduler.detail(runID: runID) else { return .failure("no run \(runID)") }
            var lines = [line(for: detail.run, of: detail.schedule, scheduler)]
            if let path = detail.transcriptPath { lines.append("transcript: \(path)") }
            if let result = detail.result {
                lines.append("reply:\n" + (result.reply.isEmpty ? "(none yet)" : result.reply))
                if let output = result.output { lines.append("structured output:\n\(output)") }
            } else if detail.run.sessionID != nil {
                lines.append("(the transcript is not there yet)")
            }
            return .success(lines.joined(separator: "\n"))
        }
        switch scheduler.history(name: name, limit: limit) {
        case let .failure(problems):
            return .failure(problems.description)
        case let .success(runs):
            guard !runs.isEmpty else { return .success("(no runs)") }
            return .success(runs.map { line(for: $0.run, of: $0.schedule, scheduler) }.joined(separator: "\n"))
        }
    }

    private func line(for run: ScheduleRun, of schedule: Schedule, _ scheduler: SchedulerService) -> String {
        var parts = [run.id, schedule.name, run.status.rawValue, run.trigger.rawValue,
                     scheduler.format(run.startedAt) + (run.endedAt.map { " → " + scheduler.format($0) } ?? "")]
        if let callsign = run.callsign { parts.append("@\(callsign)") }
        if let agent = run.agent { parts.append("on \(agent)") }
        if let sid = run.sessionID { parts.append("session \(sid)") }
        if let note = run.note { parts.append(note) }
        return parts.joined(separator: " · ")
    }
}
