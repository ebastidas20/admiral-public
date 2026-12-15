import Foundation

/// Settings → Profiles over the bridge, read-only: `profile_list`. Profiles are added, changed,
/// signed in and removed only in Settings — a profile decides which Claude subscription a tab
/// bills, so an agent may read them (to suggest one) but never make or change one.
extension BridgeCore {
    public func listProfiles() -> BridgeResult {
        guard let store = manager.claudeProfileStore else { return .failure("profiles are unavailable here") }
        let profiles = store.all()
        let fallback = profiles.first(where: \.isFallback)
        let defaultUse = fallback.map {
            "the ~/.claude login; used when no profile is given and \($0.slug) does not allow the folder"
        } ?? "the ~/.claude login; used when no profile is given"
        let defaultLine = "default — " + accountText(nil)
            + " — folders: any — config: " + tilde(manager.claudeHome.path) + " — use: \(defaultUse)"
        return .success(([defaultLine] + profiles.map(describe)).joined(separator: "\n"))
    }

    private func describe(_ p: ClaudeProfile) -> String {
        let folders = p.restrictsFolders
            ? (p.allowedFolders.isEmpty ? "none (opens nowhere)" : p.allowedFolders.map(tilde).joined(separator: ", "))
            : "any"
        let use = p.description.isEmpty ? "(no description)" : p.description
        let marked = p.isFallback ? " [used when no profile is given]" : ""
        return "\(p.slug)\(marked) — " + accountText(p.slug) + " — folders: \(folders) — config: "
            + tilde(ClaudeProfiles.configDir(slug: p.slug, defaultHome: manager.claudeHome).path)
            + " — use: \(use)"
    }

    private func accountText(_ slug: String?) -> String {
        guard let a = ClaudeProfiles.account(slug: slug, defaultHome: manager.claudeHome) else { return "not signed in" }
        return a.organization.map { "\(a.email) (\($0))" } ?? a.email
    }

    private func tilde(_ path: String) -> String { (path as NSString).abbreviatingWithTildeInPath }
}
