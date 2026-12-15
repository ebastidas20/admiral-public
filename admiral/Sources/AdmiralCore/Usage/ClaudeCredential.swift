import CryptoKit
import Foundation

/// The Claude login a config dir holds: what claude keeps in the Keychain as JSON
/// (`{"claudeAiOauth":{"accessToken":…,"subscriptionType":"max","rateLimitTier":"default_claude_max_20x",…}}`).
/// Team logins read `"subscriptionType":"team","rateLimitTier":"default_raven"`.
/// Each Claude profile has its own item, so the usage, the plan and the pace are per profile.
/// The token is only ever handed to the usage request: never logged, never written anywhere.
public struct ClaudeCredential: Equatable, Sendable {
    public let accessToken: String
    /// `"max"`, `"pro"`, `"team"`, … as claude stores it; nil when absent.
    public let subscriptionType: String?
    /// `"default_claude_max_20x"`, `"default_claude_max_5x"`, … ; nil when absent.
    public let rateLimitTier: String?

    public init(accessToken: String, subscriptionType: String? = nil, rateLimitTier: String? = nil) {
        self.accessToken = accessToken
        self.subscriptionType = subscriptionType
        self.rateLimitTier = rateLimitTier
    }

    /// The Keychain service claude names the default login's item (no `CLAUDE_CONFIG_DIR`).
    public static let baseService = "Claude Code-credentials"

    /// The Keychain generic-password service holding the login for a config dir, as Claude Code
    /// names it: the bare `baseService` when no `CLAUDE_CONFIG_DIR` is set, else that dir's path
    /// (NFC, UTF-8) hashed with SHA-256, the first 8 lowercase hex digits appended after a hyphen.
    /// `configDir` must be exactly the string claude receives as `CLAUDE_CONFIG_DIR`
    /// (`SessionManager.claudeConfigDir(profile:)`), or the two name different items.
    public static func keychainService(configDir: String?) -> String {
        guard let configDir else { return baseService }
        let digest = SHA256.hash(data: Data(configDir.precomposedStringWithCanonicalMapping.utf8))
        let hex = digest.map { String(format: "%02x", $0) }.joined()
        return baseService + "-" + hex.prefix(8)
    }

    /// The login from the Keychain item's JSON; nil for anything without an access token.
    public static func parse(_ data: Data) -> ClaudeCredential? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let oauth = root["claudeAiOauth"] as? [String: Any],
              let token = oauth["accessToken"] as? String, !token.isEmpty else { return nil }
        return ClaudeCredential(accessToken: token,
                                subscriptionType: oauth["subscriptionType"] as? String,
                                rateLimitTier: oauth["rateLimitTier"] as? String)
    }

    /// The plan's name for a tooltip ("Max 20x", "Max 5x", else the subscription capitalized:
    /// "Team", "Pro"); nil when neither says anything. A name only: whether the pills show is
    /// decided by the usage endpoint's answer (`UsagePoller.poll`), never by the plan.
    public var planName: String? {
        if isMax20x { return "Max 20x" }
        if tier.contains("max_5x") { return "Max 5x" }
        return subscriptionType.map { $0.prefix(1).uppercased() + $0.dropFirst() }
    }

    private var isMax20x: Bool { tier.contains("max_20x") }

    private var tier: String { rateLimitTier?.lowercased() ?? "" }
}
