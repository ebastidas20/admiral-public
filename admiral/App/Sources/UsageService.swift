import Foundation
import AdmiralCore

/// Polls the weekly usage of every Claude profile that has an open tab, once per profile (not
/// per tab): at launch, as soon as a tab on a new profile opens (within its 1 s check), then
/// every 5 minutes. Each
/// poll re-reads that profile's Keychain login, so a plan change or a `/login` applies at the
/// next poll. The status bar asks `reading(for:)` with its tab and draws that profile's pills.
///
/// The decisions (which profiles are due, what a poll found, what the pills show) are
/// `UsageMonitor`/`UsagePoller` in AdmiralCore; this only runs the polls and publishes.
@MainActor
final class UsageService: ObservableObject {
    /// What each profile's last poll found, keyed by profile slug (nil = the default login).
    @Published private(set) var readings: [String?: ProfileUsage] = [:]
    private var monitor = UsageMonitor()
    private var poller: UsagePoller
    private let configDir: (String?) -> String?
    /// Reads the profile's `.claude.json` (half a megabyte on a well-used login): run off the
    /// main actor, with the poll.
    private let account: @Sendable (String?) -> String?
    /// Whether polls read the real Keychain and endpoint (`UsagePoller.live`). False in every
    /// test and probe launch; the profiles probe asserts it.
    var readsRealLogins: Bool { poller.readsRealLogins }

    /// `poller` is `.live` in the real app, `.none` in a test launch. `configDir` is the
    /// profile's `CLAUDE_CONFIG_DIR` exactly as the tab is launched with it
    /// (`SessionManager.claudeConfigDir(profile:)`); `account` who the profile is signed in as.
    init(poller: UsagePoller, configDir: @escaping (String?) -> String?,
         account: @escaping @Sendable (String?) -> String?) {
        self.poller = poller
        self.configDir = configDir
        self.account = account
    }

    /// The pills' data for a tab: nil (no pills) for a tab that bills no Claude plan, or
    /// before its profile's first poll has finished.
    func reading(for session: AgentSession) -> ProfileUsage? {
        guard session.billsClaudePlan else { return nil }
        return readings[session.claudeProfile]
    }

    private var timer: Timer?
    private var openSessions: () -> [AgentSession] = { [] }
    /// Bumped by `usePoller`: a poll started before it is not recorded after it.
    private var generation = 0

    /// Checks every second for profiles due a poll, out of `sessions()`' tabs. `AppModel.start()`
    /// calls it before any probe branches off, so the profiles probe sees the app's own timer
    /// poll its fixture logins (a test launch's poller reads nothing).
    func start(sessions: @escaping () -> [AgentSession]) {
        guard timer == nil else { return }
        openSessions = sessions
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tick() }
        }
    }

    /// Starts the polls that are due for the open tabs' profiles, each recorded as it returns.
    /// Cheap when none is due. Returns the task recording them (nil when none was due), so the
    /// profiles probe can await a repoll it moves the clock for.
    @discardableResult
    func tick(now: Date = Date()) -> Task<Void, Never>? {
        let open = Set(openSessions().filter(\.billsClaudePlan).map(\.claudeProfile))
        let due = monitor.due(open: open, now: now)
        publish()
        guard !due.isEmpty else { return nil }
        let jobs = due.map { (profile: $0, dir: configDir($0)) }
        let poller = self.poller, account = self.account, generation = self.generation
        return Task { [weak self] in
            await withTaskGroup(of: Polled.self) { group in
                for job in jobs {
                    group.addTask { await Self.poll(job.profile, configDir: job.dir, poller, account) }
                }
                for await polled in group {
                    guard let self, self.generation == generation else { continue }
                    self.monitor.record(polled.profile, polled.outcome, account: polled.account, now: Date())
                    self.publish()
                }
            }
        }
    }

    private struct Polled: Sendable {
        let profile: String?
        let outcome: UsagePollOutcome
        let account: String?
    }

    /// One profile's poll and account, off the main actor (a subprocess, a request, a file read).
    private nonisolated static func poll(_ profile: String?, configDir: String?, _ poller: UsagePoller,
                                         _ account: @Sendable (String?) -> String?) async -> Polled {
        Polled(profile: profile, outcome: await poller.poll(configDir: configDir), account: account(profile))
    }

    /// For `-probeProfilesUI` only: polls through `poller` (fixture logins) from now on, starting
    /// over so every open profile is due at the next tick.
    func usePoller(_ poller: UsagePoller) {
        self.poller = poller
        generation += 1
        monitor = UsageMonitor()
        publish()
    }

    private func publish() {
        if readings != monitor.profiles { readings = monitor.profiles }
    }
}

extension UsagePoller {
    /// The real reads: the Keychain item through `/usr/bin/security` (in the item's access list,
    /// so no Keychain prompt) and Anthropic's usage endpoint. The token goes into the request
    /// header and nowhere else.
    static let live = UsagePoller(readsRealLogins: true,
                                  readCredential: { await KeychainCLI.password(service: $0) },
                                  fetchUsage: { await UsageEndpoint.fetch(accessToken: $0) })
}

/// `security find-generic-password -s <service> -w`, off the main thread, bounded.
enum KeychainCLI {
    static let timeout: TimeInterval = 10

    static func password(service: String) async -> Data? {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                continuation.resume(returning: run(service: service))
            }
        }
    }

    private static func run(service: String) -> Data? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/security")
        process.arguments = ["find-generic-password", "-s", service, "-w"]
        let out = Pipe()
        process.standardOutput = out
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        do { try process.run() } catch { return nil }
        // A Keychain dialog would hold it open: never wait past the bound.
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout) {
            if process.isRunning { process.terminate() }
        }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0, !data.isEmpty else { return nil }
        return data
    }
}

/// `GET https://api.anthropic.com/api/oauth/usage` with the profile's OAuth token.
enum UsageEndpoint {
    static let url = URL(string: "https://api.anthropic.com/api/oauth/usage")!
    /// No cache, no cookies, nothing written to disk.
    private static let session = URLSession(configuration: .ephemeral)

    static func fetch(accessToken: String) async -> (status: Int, body: Data)? {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        request.setValue("oauth-2025-04-20", forHTTPHeaderField: "anthropic-beta")
        guard let (data, response) = try? await session.data(for: request),
              let http = response as? HTTPURLResponse else { return nil }
        return (http.statusCode, data)
    }
}
