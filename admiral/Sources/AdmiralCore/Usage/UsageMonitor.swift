import Foundation

/// What one poll of a profile found. The endpoint's answer decides, never the plan: any login
/// whose answer carries the week's usage shows the pills.
public enum UsagePollOutcome: Equatable, Sendable {
    /// No login (the endpoint was not asked), or the endpoint answered with no weekly usage at
    /// all (a plan without a weekly limit): the pills are hidden.
    case ineligible
    /// The endpoint answered with the week's usage.
    case read(WeeklyUsage, plan: String?)
    /// The usage could not be read: a refused request, no answer, a `seven_day` block that does
    /// not parse. Hidden until the profile has read once (`UsageMonitor.record`), unknown after.
    case failed(plan: String?, why: UsageFailure)
}

/// Why a profile's usage could not be read, for the unknown pill's tooltip.
public enum UsageFailure: Equatable, Sendable {
    /// 401 or 403: the login's access token has expired. Claude Code renews it only while it
    /// runs, so a profile whose tabs sat idle for hours stays here until claude next runs on it.
    case signedOut
    /// Anything else: no answer, another status, a body without the week's usage.
    case unavailable

    /// From the endpoint's status (nil = it never answered).
    public init(status: Int?) {
        self = status == 401 || status == 403 ? .signedOut : .unavailable
    }

    /// The unknown state's explanation, the same in both pills' tooltips.
    public var explanation: String {
        switch self {
        case .signedOut:
            return "This profile\u{2019}s sign-in has expired. It renews the next time claude runs on this profile; "
                + "Admiral asks again every 5 minutes."
        case .unavailable:
            return "The weekly usage could not be read. Admiral asks again every 5 minutes."
        }
    }
}

/// One poll of one profile: read its login from the Keychain and, for any login with an access
/// token, ask the endpoint; its answer decides whether the pills show. Both reads are injected,
/// so tests and probes use fixtures and never touch the real Keychain or the network.
public struct UsagePoller: Sendable {
    /// Whether these reads are the real Keychain and endpoint (the App's `.live`). The profiles
    /// probe asserts an isolated launch never polls with one.
    public let readsRealLogins: Bool
    /// The Keychain item's JSON for a service name (`ClaudeCredential.keychainService`), or nil.
    public var readCredential: @Sendable (_ service: String) async -> Data?
    /// The usage endpoint's status and body for an access token, or nil when it never answered.
    public var fetchUsage: @Sendable (_ accessToken: String) async -> (status: Int, body: Data)?

    public init(readsRealLogins: Bool = false,
                readCredential: @escaping @Sendable (String) async -> Data?,
                fetchUsage: @escaping @Sendable (String) async -> (status: Int, body: Data)?) {
        self.readsRealLogins = readsRealLogins
        self.readCredential = readCredential
        self.fetchUsage = fetchUsage
    }

    /// Reads nothing: every profile is ineligible, so no pill shows. For test launches.
    public static let none = UsagePoller(readCredential: { _ in nil }, fetchUsage: { _ in nil })

    /// Whether this launch may read the real Keychain logins and call the endpoint: only the real
    /// app running real claude tabs on the real `~/.claude`. A test executable, a test claude
    /// home (`-uiTestClaudeHome`) or an isolated support dir (`ADMIRAL_SUPPORT_DIR`, as every UI
    /// test and probe runs) reads nothing — unless an isolated dev build opts back in with
    /// `ADMIRAL_USAGE_LIVE=1` (never a test claude home or a test executable).
    public static func readsRealLogins(realClaude: Bool, testClaudeHome: Bool, environment: [String: String]) -> Bool {
        guard realClaude, !testClaudeHome else { return false }
        let isolated = environment["ADMIRAL_SUPPORT_DIR"].map { !$0.isEmpty } == true
        return !isolated || environment["ADMIRAL_USAGE_LIVE"] == "1"
    }

    /// `configDir` is the profile's `CLAUDE_CONFIG_DIR` (nil = the default login). Any plan is
    /// asked: a 200 with the week's usage reads, a 200 with no `seven_day` at all is a plan
    /// without a weekly limit (hidden), anything else failed.
    public func poll(configDir: String?) async -> UsagePollOutcome {
        let service = ClaudeCredential.keychainService(configDir: configDir)
        guard let credential = await readCredential(service).flatMap(ClaudeCredential.parse) else { return .ineligible }
        let plan = credential.planName
        let response = await fetchUsage(credential.accessToken)
        guard let response, response.status == 200 else {
            return .failed(plan: plan, why: UsageFailure(status: response?.status))
        }
        if let usage = WeeklyUsage.parse(response.body) { return .read(usage, plan: plan) }
        return WeeklyUsage.reportsNoWeek(response.body) ? .ineligible : .failed(plan: plan, why: .unavailable)
    }
}

/// What the status bar shows for a profile at a moment.
public enum UsageDisplay: Equatable, Sendable {
    /// No usage data for this login (no login, no weekly limit, never read yet): neither pill.
    case hidden
    /// The profile has read before, but there is no reading to trust now: no chevron lit,
    /// "Usage unavailable", "—".
    case unknown
    case known(UsagePace)

    /// The pace to draw; nil when hidden or unknown. The pills read only this.
    public var pace: UsagePace? {
        if case let .known(pace) = self { return pace }
        return nil
    }
}

/// The last thing known about one profile's weekly usage.
public struct ProfileUsage: Equatable, Sendable {
    public var eligible: Bool
    public var plan: String?
    /// Who the profile is signed in as, for the tooltip (nil when not known).
    public var account: String?
    /// The last good reading and when it was taken; kept through a failed poll until it is stale.
    public var usage: WeeklyUsage?
    public var readAt: Date?
    /// Why the last poll found nothing; nil after a good one.
    public var failure: UsageFailure?
    /// Set for an ACP agent's reading (`SessionManager.agentUsage`): the tooltips name the agent.
    public var agentName: String?

    public init(eligible: Bool, plan: String? = nil, account: String? = nil,
                usage: WeeklyUsage? = nil, readAt: Date? = nil, failure: UsageFailure? = nil,
                agentName: String? = nil) {
        self.eligible = eligible
        self.plan = plan
        self.account = account
        self.usage = usage
        self.readAt = readAt
        self.failure = failure
        self.agentName = agentName
    }

    /// The pills at `now`, and the one place that decides whether they are drawn at all (the
    /// status bar asks this): hidden for a login with no usage data (`eligible` false); unknown
    /// with no reading, a reading older than `UsageMonitor.staleAfter`, or one whose week is
    /// over; else the pace, projected to `now`. An agent's reading that is missing or stale is
    /// hidden, not unknown: agents push one rarely and nothing re-polls them.
    public func display(now: Date) -> UsageDisplay {
        guard eligible else { return .hidden }
        guard let usage, let readAt, now.timeIntervalSince(readAt) <= UsageMonitor.staleAfter,
              let pace = UsagePace.project(usage, now: now) else { return agentName == nil ? .unknown : .hidden }
        return .known(pace)
    }

    /// The pace pill's tooltip: whose usage, the level's words (the compact pill draws only its
    /// chevrons), how much is used, where it ends, when it resets. `profile` is the profile's
    /// name (`"default"` for the `~/.claude` login); `formatDate` renders the reset time in the
    /// user's locale.
    public func paceHelp(profile: String, now: Date, formatDate: (Date) -> String) -> String {
        let head = "Weekly usage pace \u{2014} " + whose(profile)
        guard let pace = display(now: now).pace else { return head + "\n" + unknownText }
        let ending: String
        if let early = pace.earlyBy, pace.used >= 100 {
            ending = "The weekly limit is reached; it resets in \(UsagePace.spokenDuration(early))."
        } else if pace.reachesLimitAtReset {
            ending = "At this pace the limit is reached at about the reset."
        } else if let early = pace.earlyBy {
            ending = "At this pace the limit is reached \(UsagePace.spokenDuration(early)) before the reset."
        } else {
            ending = "At this pace the week ends near \(Int(pace.projected.rounded()))%."
        }
        return head + "\n\(pace.label) \u{2014} \(UsagePace.percentLabel(pace.used)) of the weekly limit used. \(ending)"
            + "\nResets \(formatDate(pace.resetsAt))."
    }

    /// The percent pill's tooltip.
    public func percentHelp(profile: String, now: Date, formatDate: (Date) -> String) -> String {
        let head = "Weekly limit used \u{2014} " + whose(profile)
        guard let pace = display(now: now).pace else { return head + "\n" + unknownText }
        return head + "\n\(UsagePace.percentLabel(pace.used)) used; "
            + "\(Int(pace.projected.rounded()))% projected at the reset, \(formatDate(pace.resetsAt))."
    }

    /// Why there is no reading: the last poll's failure, else (not read yet, or too old) the plain one.
    private var unknownText: String { (failure ?? .unavailable).explanation }

    private func whose(_ profile: String) -> String {
        if let agentName { return "Agent \u{201C}\(agentName)\u{201D}" }
        let details = [account, plan].compactMap { $0 }
        return "Claude profile \u{201C}\(profile)\u{201D}"
            + (details.isEmpty ? "" : " (\(details.joined(separator: ", ")))")
    }
}

/// The weekly usage of every profile with an open Claude tab: which profiles are due a poll,
/// and what each one's last poll found. Pure state; `UsageService` (App) runs the polls.
/// Keyed by the profile slug, nil for the default `~/.claude` login.
public struct UsageMonitor: Equatable, Sendable {
    /// How often a profile is polled while it has an open tab.
    public static let pollInterval: TimeInterval = 5 * 60
    /// A reading older than this is not shown: a failed poll falls back to unknown, never to an
    /// old level.
    public static let staleAfter: TimeInterval = 30 * 60

    public private(set) var profiles: [String?: ProfileUsage] = [:]
    private var lastAttempt: [String?: Date] = [:]
    private var inFlight: Set<String?> = []

    public init() {}

    /// The profiles to poll now, out of those with an open Claude tab: one never polled (a tab
    /// on a new profile just opened, or the app just started) or last polled
    /// `pollInterval` ago, and not already being polled. Each is marked as being polled.
    /// Profiles with no open tab any more are forgotten.
    public mutating func due(open: Set<String?>, now: Date) -> [String?] {
        for key in Array(profiles.keys) where !open.contains(key) { profiles.removeValue(forKey: key) }
        for key in Array(lastAttempt.keys) where !open.contains(key) { lastAttempt.removeValue(forKey: key) }
        let due = open.filter { key in
            !inFlight.contains(key)
                && lastAttempt[key].map { now.timeIntervalSince($0) >= Self.pollInterval } ?? true
        }
        .sorted { ($0 ?? "") < ($1 ?? "") }
        for key in due {
            inFlight.insert(key)
            lastAttempt[key] = now
        }
        return due
    }

    /// Records a poll's outcome. A failure keeps the last good reading (it ages out by
    /// `staleAfter`); an answer with no usage data, or a lost login, drops it. A failure on a
    /// profile that has not read since it was last ineligible (or ever) stays hidden: a plan
    /// without usage data, or a flaky first poll, never draws "Usage unavailable".
    public mutating func record(_ profile: String?, _ outcome: UsagePollOutcome, account: String?, now: Date) {
        inFlight.remove(profile)
        var entry = profiles[profile] ?? ProfileUsage(eligible: false)
        entry.account = account
        switch outcome {
        case .ineligible:
            entry = ProfileUsage(eligible: false, account: account)
        case let .read(usage, plan):
            entry.eligible = true
            entry.plan = plan
            entry.usage = usage
            entry.readAt = now
            entry.failure = nil
        case let .failed(plan, why):
            // `eligible` is left as it was: true only after a read, so a never-read profile
            // stays hidden and one that has read goes unknown (then stale).
            entry.plan = plan
            entry.failure = why
        }
        profiles[profile] = entry
    }

    /// The last known usage of `profile`; nil before its first poll finished.
    public func usage(for profile: String?) -> ProfileUsage? { profiles[profile] }
}

public extension AgentSession {
    /// Whether this tab's claude bills a Claude plan: a claude tab on this Mac, on Anthropic.
    /// A shell, an ACP agent and a CC Switch custom-model tab do not, so they show no usage.
    var billsClaudePlan: Bool {
        guard agentType.isManaged, case .pty = backend else { return false }
        return providerID == nil
    }
}
