import Foundation

/// Claude account profiles: a tab can run claude logged into a different Claude subscription
/// than the default one. A profile is a claude config dir, `~/.claude-<slug>`, handed to claude
/// as `CLAUDE_CONFIG_DIR`; logging in there (`/login`) binds that dir — and every claude launched
/// with it — to that account. The default profile is no profile: no `CLAUDE_CONFIG_DIR`,
/// `~/.claude`, today's login.
///
/// A fresh config dir starts empty, so `provision` links the parts that describe *how you
/// work* back to `~/.claude` (settings and its global hooks, CLAUDE.md, skills, commands,
/// agents, plugins, and `projects` — which holds auto-memory and transcripts). What stays per
/// profile is what belongs to the account or to one running claude: the login (Keychain, keyed
/// by config dir), `.claude.json` (account, onboarding, per-folder trust), and `sessions/` (the
/// live pid files Admiral reads status and messaging sockets from).
public enum ClaudeProfiles {
    /// The parts of `~/.claude` a new profile links to instead of starting without.
    public static let sharedItems = [
        "settings.json", "CLAUDE.md", "keybindings.json",
        "skills", "commands", "agents", "hooks", "plugins", "output-styles",
        "projects",
    ]

    /// Lowercase letters, digits and single hyphens between them (`team`, `work-2`), at most 32
    /// characters. `default` is the profile that has no dir, so it is not a name you can add.
    public static func isValidSlug(_ slug: String) -> Bool {
        guard (1...32).contains(slug.count), slug != "default" else { return false }
        return slug.range(of: #"^[a-z0-9]+(-[a-z0-9]+)*$"#, options: .regularExpression) != nil
    }

    /// The profile's config dir: `.claude-<slug>` beside the default one (`~/.claude`).
    public static func configDir(slug: String, defaultHome: URL) -> URL {
        defaultHome.deletingLastPathComponent().appendingPathComponent(".claude-\(slug)", isDirectory: true)
    }

    /// The `.claude.json` claude reads for a home: beside the default `~/.claude`, but inside
    /// a dir handed over as `CLAUDE_CONFIG_DIR`.
    public static func globalConfigURL(slug: String?, defaultHome: URL) -> URL {
        guard let slug else { return ClaudeProjectTrust.configURL(claudeHome: defaultHome) }
        return configDir(slug: slug, defaultHome: defaultHome).appendingPathComponent(".claude.json")
    }

    /// Who a profile is logged in as, from claude's own `oauthAccount` in its `.claude.json`.
    public struct Account: Equatable, Sendable {
        public let email: String
        public let organization: String?
    }

    /// The account `slug` (nil = default) is logged into, or nil when it has not logged in yet.
    /// Read from the file only: the credential itself stays in the Keychain, untouched.
    public static func account(slug: String?, defaultHome: URL) -> Account? {
        guard let data = try? Data(contentsOf: globalConfigURL(slug: slug, defaultHome: defaultHome)),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let oauth = root["oauthAccount"] as? [String: Any],
              let email = oauth["emailAddress"] as? String, !email.isEmpty else { return nil }
        let org = (oauth["organizationName"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        return Account(email: email, organization: org)
    }

    public enum ProvisionError: Error, Equatable, CustomStringConvertible {
        case invalidSlug(String)
        case io(String)

        public var description: String {
            switch self {
            case let .invalidSlug(s):
                return "\u{201C}\(s)\u{201D} is not a profile name: use lowercase letters, digits and hyphens"
            case let .io(message): return message
            }
        }
    }

    /// Creates the profile's dir and links the shared parts of `defaultHome` into it. Safe to
    /// run again: anything already in the dir (a link, or a file the profile made its own) is
    /// left alone. The user-scope MCP servers live in `~/.claude.json`, beside the account, so
    /// they are copied into the profile's own `.claude.json` when it has none yet — Admiral's
    /// bridge reaches every tab through `--mcp-config` regardless.
    /// The `~/.claude` login, named explicitly: what `"default"` means wherever a profile is given.
    public static let defaultName = "default"

    /// The profile a NEW tab in `cwd` runs under, for an entry point that may leave it unsaid
    /// (MCP `commission`, a schedule run, the New form's preselection). `"default"` is the
    /// `~/.claude` login (nil); a name is kept as given (its own checks refuse an unknown or
    /// out-of-folder one); nothing given = the profile marked as the fallback when its folder
    /// rule allows `cwd`, else the `~/.claude` login. Restore, reload and fork never ask: a tab
    /// keeps the profile it was made with.
    public static func resolve(_ requested: String?, cwd: String, among profiles: [ClaudeProfile]) -> String? {
        let name = requested?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if name == defaultName { return nil }
        if !name.isEmpty { return name }
        guard let fallback = profiles.first(where: \.isFallback), fallback.allows(cwd: cwd) else { return nil }
        return fallback.slug
    }

    @discardableResult
    public static func provision(slug: String, defaultHome: URL) throws -> URL {
        guard isValidSlug(slug) else { throw ProvisionError.invalidSlug(slug) }
        let fm = FileManager.default
        let dir = configDir(slug: slug, defaultHome: defaultHome)
        do {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        } catch {
            throw ProvisionError.io("could not create \(dir.path): \(error.localizedDescription)")
        }
        for item in sharedItems {
            let source = defaultHome.appendingPathComponent(item)
            let link = dir.appendingPathComponent(item)
            guard fm.fileExists(atPath: source.path),
                  (try? fm.destinationOfSymbolicLink(atPath: link.path)) == nil,
                  !fm.fileExists(atPath: link.path) else { continue }
            try? fm.createSymbolicLink(at: link, withDestinationURL: source)
        }
        let profileConfig = dir.appendingPathComponent(".claude.json")
        if !fm.fileExists(atPath: profileConfig.path),
           let data = try? Data(contentsOf: ClaudeProjectTrust.configURL(claudeHome: defaultHome)),
           let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let servers = root["mcpServers"] as? [String: Any], !servers.isEmpty,
           let out = try? JSONSerialization.data(withJSONObject: ["mcpServers": servers],
                                                 options: [.prettyPrinted, .sortedKeys]) {
            try? out.write(to: profileConfig, options: .atomic)
        }
        return dir
    }
}

/// One profile Admiral offers. `restrictsFolders` on = a tab may run under it only in one of
/// `allowedFolders` or a folder inside one — e.g. the Team account only in the work repos.
public struct ClaudeProfile: Codable, Equatable, Identifiable, Sendable {
    public var slug: String
    public var restrictsFolders: Bool
    /// Absolute folders (`~` allowed). Ignored while `restrictsFolders` is off.
    public var allowedFolders: [String]
    /// When to use this profile, in the user's words ("Example Corp work — the company
    /// Team plan"). Agents read it from `profile_list` to pick a profile for a tab; Settings
    /// shows it under the name. Empty = none given.
    public var description: String
    /// The profile a tab runs under when none is given (`ClaudeProfiles.resolve`) — at most
    /// one per list (`ClaudeProfileStore.setFallback`). Off on every profile = the `~/.claude` login.
    public var isFallback: Bool
    /// The profile's color as `#RRGGBB`, picked in Settings; nil = one derived from the name.
    /// Marks its avatar and the dot on every tab running under it.
    public var colorHex: String?

    public var id: String { slug }

    public init(slug: String, restrictsFolders: Bool = false, allowedFolders: [String] = [],
                description: String = "", isFallback: Bool = false, colorHex: String? = nil) {
        self.slug = slug
        self.restrictsFolders = restrictsFolders
        self.allowedFolders = allowedFolders
        self.description = description
        self.isFallback = isFallback
        self.colorHex = colorHex
    }

    private enum CodingKeys: String, CodingKey {
        case slug, restrictsFolders, allowedFolders, description, isFallback, colorHex
    }

    /// A list saved before descriptions existed decodes with an empty one.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        slug = try c.decode(String.self, forKey: .slug)
        restrictsFolders = try c.decodeIfPresent(Bool.self, forKey: .restrictsFolders) ?? false
        allowedFolders = try c.decodeIfPresent([String].self, forKey: .allowedFolders) ?? []
        description = try c.decodeIfPresent(String.self, forKey: .description) ?? ""
        isFallback = try c.decodeIfPresent(Bool.self, forKey: .isFallback) ?? false
        colorHex = try c.decodeIfPresent(String.self, forKey: .colorHex)
    }

    /// Whether a tab may open in `cwd` under this profile. With the restriction on and no
    /// folders listed, nothing is allowed. Both sides are compared with `~` expanded, symlinks
    /// resolved and trailing slashes gone, so `/repo-other` never passes for `/repo`.
    public func allows(cwd: String) -> Bool {
        guard restrictsFolders else { return true }
        let target = Self.normalized(cwd)
        return allowedFolders.contains { folder in
            let root = Self.normalized(folder)
            guard !root.isEmpty else { return false }
            return target == root || target.hasPrefix(root == "/" ? "/" : root + "/")
        }
    }

    static func normalized(_ path: String) -> String {
        let trimmed = path.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return "" }
        let expanded = (trimmed as NSString).expandingTildeInPath
        guard (expanded as NSString).isAbsolutePath else { return "" }
        var out = URL(fileURLWithPath: expanded).resolvingSymlinksInPath().standardizedFileURL.path
        while out.count > 1 && out.hasSuffix("/") { out.removeLast() }
        return out
    }

    /// Why `cwd` is refused, for the New form and the log; nil when it is allowed.
    public func refusal(cwd: String) -> String? {
        guard !allows(cwd: cwd) else { return nil }
        let list = allowedFolders.isEmpty ? "(none listed)" : allowedFolders.joined(separator: ", ")
        return "profile \(slug) opens only in: \(list)"
    }
}

/// The profiles Admiral offers, in the order they were added — a JSON file in the support dir,
/// so an isolated run (`ADMIRAL_SUPPORT_DIR`) has its own list. Removing a profile only takes
/// it off this list: its dir and login stay, and adding the name again picks them up.
public final class ClaudeProfileStore: @unchecked Sendable {
    public let url: URL

    public init(supportDir: URL) {
        url = supportDir.appendingPathComponent("claude-profiles.json")
    }

    public func all() -> [ClaudeProfile] {
        guard let data = try? Data(contentsOf: url),
              let list = try? JSONDecoder().decode([ClaudeProfile].self, from: data) else { return [] }
        return list.filter { ClaudeProfiles.isValidSlug($0.slug) }
    }

    public func profile(_ slug: String) -> ClaudeProfile? { all().first { $0.slug == slug } }

    /// Adds `slug` (no-op if listed). Refuses a name that is not a slug.
    public func add(_ slug: String, description: String = "") throws {
        guard ClaudeProfiles.isValidSlug(slug) else { throw ClaudeProfiles.ProvisionError.invalidSlug(slug) }
        var list = all()
        guard !list.contains(where: { $0.slug == slug }) else { return }
        list.append(ClaudeProfile(slug: slug, description: description))
        try save(list)
    }

    /// Replaces the listed profile with the same slug (its folder rule). No-op if not listed.
    public func update(_ profile: ClaudeProfile) {
        var list = all()
        guard let i = list.firstIndex(where: { $0.slug == profile.slug }) else { return }
        if profile.isFallback {  // at most one fallback
            for j in list.indices { list[j].isFallback = false }
        }
        list[i] = profile
        try? save(list)
    }

    /// Sets `slug`'s description, written at once. Line breaks become spaces (profile_list is
    /// one line per profile) and the ends are trimmed. Reads the file fresh, so no other field
    /// is overwritten. False if the profile isn't listed or the file can't be written.
    @discardableResult
    public func setDescription(_ slug: String, _ text: String) -> Bool {
        let flat = text.components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        return edit(slug) { $0.description = flat }
    }

    /// Sets `slug`'s color (`#RRGGBB`; nil = derived from the name), written at once.
    @discardableResult
    public func setColor(_ slug: String, _ hex: String?) -> Bool {
        edit(slug) { $0.colorHex = hex }
    }

    private func edit(_ slug: String, _ change: (inout ClaudeProfile) -> Void) -> Bool {
        var list = all()
        guard let i = list.firstIndex(where: { $0.slug == slug }) else { return false }
        change(&list[i])
        return (try? save(list)) != nil
    }

    /// Marks `slug` as the profile used when none is given, clearing any other; nil = none
    /// (the `~/.claude` login).
    public func setFallback(_ slug: String?) {
        let list = all().map { p -> ClaudeProfile in
            var p = p
            p.isFallback = (p.slug == slug)
            return p
        }
        try? save(list)
    }

    /// The marked fallback, if any.
    public var fallback: ClaudeProfile? { all().first(where: \.isFallback) }

    public func remove(_ slug: String) {
        try? save(all().filter { $0.slug != slug })
    }

    private func save(_ list: [ClaudeProfile]) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(list).write(to: url, options: .atomic)
    }
}
