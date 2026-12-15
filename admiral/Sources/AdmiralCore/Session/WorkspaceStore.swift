import Foundation
import Combine

/// A folder the user opens tabs in, saved under a name (Settings → Workspaces). The New Session
/// form picks one by name; MCP `workspace_*` tools manage the list. Not to be confused with an
/// ACP agent's `AcpWorkspace` (where that agent runs).
///
/// `folder` is stored with `~` abbreviated, so the list reads the same on any Mac with the same
/// layout; every comparison expands it first (`normalizedFolder`). `trusted` on = a claude tab
/// opened in exactly this folder, under any profile, skips Claude Code's "Do you trust this
/// folder?" dialog: Admiral marks it accepted in that profile's `.claude.json` before spawn.
public struct SavedWorkspace: Codable, Equatable, Identifiable, Sendable {
    public var id: UUID
    public var name: String
    public var folder: String
    public var trusted: Bool

    public init(id: UUID = UUID(), name: String, folder: String, trusted: Bool = true) {
        self.id = id
        self.name = name
        self.folder = Self.abbreviated(folder)
        self.trusted = trusted
    }

    private enum CodingKeys: String, CodingKey { case id, name, folder, trusted }

    /// A hand-edited entry missing `trusted` or `id` still loads (trusted, a fresh id).
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        name = try c.decode(String.self, forKey: .name)
        folder = try c.decode(String.self, forKey: .folder)
        trusted = try c.decodeIfPresent(Bool.self, forKey: .trusted) ?? true
    }

    /// The folder with `~` expanded: what a tab is launched in.
    public var expandedFolder: String { (folder as NSString).expandingTildeInPath }

    /// Whether the folder is a directory on this Mac right now. Read live: Settings badges a
    /// missing one, and the New form will not open a tab there.
    public var exists: Bool { Self.isFolder(expandedFolder) }

    /// Whether `cwd` is this folder itself (the trust rule: exactly here, not below).
    public func isFolder(of cwd: String) -> Bool {
        let mine = Self.normalizedFolder(folder)
        return !mine.isEmpty && Self.normalizedFolder(cwd) == mine
    }

    /// Whether `cwd` is this folder or a folder inside it (where Settings counts open tabs).
    public func contains(cwd: String) -> Bool {
        let mine = Self.normalizedFolder(folder)
        let target = Self.normalizedFolder(cwd)
        guard !mine.isEmpty, !target.isEmpty else { return false }
        return target == mine || target.hasPrefix(mine == "/" ? "/" : mine + "/")
    }

    /// How many of `cwds` (the open tabs' folders) are in this workspace.
    public func openTabCount(_ cwds: [String]) -> Int { cwds.filter(contains(cwd:)).count }

    /// "3 tabs", "1 tab", or nothing for none — the count Settings shows on a row.
    public static func tabCountText(_ count: Int) -> String {
        count == 0 ? "" : count == 1 ? "1 tab" : "\(count) tabs"
    }

    /// The name a folder gets when none is given: its last path component (`~/pp/hie` → `hie`).
    public static func defaultName(for folder: String) -> String {
        let path = (folder.trimmingCharacters(in: .whitespacesAndNewlines) as NSString).expandingTildeInPath
        var trimmed = path
        while trimmed.count > 1 && trimmed.hasSuffix("/") { trimmed.removeLast() }
        let last = (trimmed as NSString).lastPathComponent
        return last == "/" ? "" : last
    }

    /// `~` abbreviated, trailing slash gone, surrounding space trimmed: the stored form.
    public static func abbreviated(_ folder: String) -> String {
        var path = (folder.trimmingCharacters(in: .whitespacesAndNewlines) as NSString).expandingTildeInPath
        while path.count > 1 && path.hasSuffix("/") { path.removeLast() }
        return path.isEmpty ? "" : (path as NSString).abbreviatingWithTildeInPath
    }

    /// The form two folders are compared in: `~` expanded, symlinks resolved, trailing slashes
    /// gone. Empty for anything that is not an absolute path.
    public static func normalizedFolder(_ path: String) -> String { ClaudeProfile.normalized(path) }

    public static func isFolder(_ expandedPath: String) -> Bool {
        var isDir: ObjCBool = false
        return FileManager.default.fileExists(atPath: expandedPath, isDirectory: &isDir) && isDir.boolValue
    }
}

/// Why a workspace was not saved. `description` is the text an MCP caller reads;
/// `inlineMessage` is the line under a Settings field.
public enum WorkspaceError: Error, Equatable, CustomStringConvertible {
    case nameRequired
    case nameTaken(String)
    case notAFolder(String)
    case notFound(String, available: [String])

    public var description: String {
        switch self {
        case .nameRequired: return "A workspace needs a name."
        case let .nameTaken(name): return "A workspace named \(name) already exists."
        case let .notAFolder(path): return "Not a folder: \(path)"
        case let .notFound(name, available):
            return available.isEmpty
                ? "No workspace named \(name). No workspaces are saved."
                : "No workspace named \(name). Workspaces: \(available.joined(separator: ", "))."
        }
    }

    /// The sheet and the Settings card say it to the person typing.
    public var inlineMessage: String {
        switch self {
        case let .nameTaken(name): return "\u{201C}\(name)\u{201D} is taken. Pick another name."
        default: return description
        }
    }
}

/// Settings → Workspaces on disk: `<support>/workspaces.json`, so an isolated run
/// (`ADMIRAL_SUPPORT_DIR`) has its own list. Published, so an open Settings pane and the New
/// form redraw when an MCP tool changes it. Every write goes to disk at once.
@MainActor
public final class WorkspaceStore: ObservableObject {
    public let url: URL
    /// In the order the New Session menu lists them (drag to reorder in Settings).
    @Published public private(set) var workspaces: [SavedWorkspace] = []
    /// The workspace the last tab was opened in from the New form; it opens there next time.
    @Published public private(set) var lastUsedID: UUID?

    private struct File: Codable {
        var workspaces: [SavedWorkspace]
        var lastUsed: UUID?
    }

    public init(supportDir: URL) {
        url = supportDir.appendingPathComponent("workspaces.json")
        reload()
    }

    /// Re-reads the file (a hand edit, another instance on the same support dir).
    public func reload() {
        guard let data = try? Data(contentsOf: url),
              let file = try? JSONDecoder().decode(File.self, from: data) else {
            workspaces = []
            lastUsedID = nil
            return
        }
        workspaces = file.workspaces
        lastUsedID = file.lastUsed.flatMap { id in file.workspaces.contains { $0.id == id } ? id : nil }
    }

    // MARK: - Lookup

    public func workspace(_ id: UUID?) -> SavedWorkspace? {
        id.flatMap { id in workspaces.first { $0.id == id } }
    }

    /// By name, case-insensitively (surrounding space ignored).
    public func workspace(named name: String) -> SavedWorkspace? {
        let wanted = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return workspaces.first { $0.name.caseInsensitiveCompare(wanted) == .orderedSame }
    }

    /// The workspace saved for exactly `folder`, if any.
    public func workspace(forFolder folder: String) -> SavedWorkspace? {
        workspaces.first { $0.isFolder(of: folder) }
    }

    /// Whether a claude tab opened in `cwd` is auto-trusted: `cwd` is a saved workspace's
    /// folder and that workspace has Trust in Claude Code on.
    public func trusts(cwd: String) -> Bool {
        workspaces.contains { $0.trusted && $0.isFolder(of: cwd) }
    }

    /// The last-used workspace while its folder exists, else the first one that does; nil when
    /// none can open (the New form then starts on Other folder).
    public var startingWorkspace: SavedWorkspace? {
        if let last = workspace(lastUsedID), last.exists { return last }
        return workspaces.first(where: \.exists)
    }

    // MARK: - Validation

    /// Why `name` cannot be used (`except` = the workspace being renamed); nil when it can.
    public func nameProblem(_ name: String, except id: UUID? = nil) -> WorkspaceError? {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .nameRequired }
        if let other = workspace(named: trimmed), other.id != id { return .nameTaken(other.name) }
        return nil
    }

    /// Why `folder` cannot be used; nil when it is a directory on this Mac.
    public static func folderProblem(_ folder: String) -> WorkspaceError? {
        let trimmed = folder.trimmingCharacters(in: .whitespacesAndNewlines)
        let expanded = (trimmed as NSString).expandingTildeInPath
        guard !trimmed.isEmpty, (expanded as NSString).isAbsolutePath, SavedWorkspace.isFolder(expanded) else {
            return .notAFolder(trimmed.isEmpty ? "(empty)" : SavedWorkspace.abbreviated(trimmed))
        }
        return nil
    }

    // MARK: - Changes

    /// Saves `folder` under `name` (nil or blank = the folder's own name), at the end of the list.
    @discardableResult
    public func add(folder: String, name: String? = nil, trusted: Bool = true) -> Result<SavedWorkspace, WorkspaceError> {
        if let problem = Self.folderProblem(folder) { return .failure(problem) }
        let given = name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let finalName = given.isEmpty ? SavedWorkspace.defaultName(for: folder) : given
        if let problem = nameProblem(finalName) { return .failure(problem) }
        let created = SavedWorkspace(name: finalName, folder: folder, trusted: trusted)
        workspaces.append(created)
        save()
        return .success(created)
    }

    /// Changes only what is given. A new name must be free; a new folder must exist.
    @discardableResult
    public func update(_ id: UUID, name: String? = nil, folder: String? = nil,
                       trusted: Bool? = nil) -> Result<SavedWorkspace, WorkspaceError> {
        guard let i = workspaces.firstIndex(where: { $0.id == id }) else {
            return .failure(.notFound(id.uuidString, available: workspaces.map(\.name)))
        }
        var changed = workspaces[i]
        if let name {
            if let problem = nameProblem(name, except: id) { return .failure(problem) }
            changed.name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if let folder {
            if let problem = Self.folderProblem(folder) { return .failure(problem) }
            changed.folder = SavedWorkspace.abbreviated(folder)
        }
        if let trusted { changed.trusted = trusted }
        if changed != workspaces[i] {
            workspaces[i] = changed
            save()
        }
        return .success(changed)
    }

    /// Forgets the workspace. The folder and any tabs open in it are not touched.
    public func remove(_ id: UUID) {
        guard workspaces.contains(where: { $0.id == id }) else { return }
        workspaces.removeAll { $0.id == id }
        if lastUsedID == id { lastUsedID = nil }
        save()
    }

    /// Drag to reorder: `id` takes `target`'s place, and `target` steps one toward where `id`
    /// was — so dragging over a row, up or down, swaps past it.
    public func move(_ id: UUID, to target: UUID) {
        guard id != target, let from = workspaces.firstIndex(where: { $0.id == id }),
              let to = workspaces.firstIndex(where: { $0.id == target }) else { return }
        let item = workspaces.remove(at: from)
        workspaces.insert(item, at: to)
        save()
    }

    /// Remembers the workspace a tab was just opened in, for the next New form.
    public func markUsed(_ id: UUID?) {
        guard lastUsedID != id, id == nil || workspace(id) != nil else { return }
        lastUsedID = id
        save()
    }

    private func save() {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        guard let data = try? encoder.encode(File(workspaces: workspaces, lastUsed: lastUsedID)) else { return }
        try? PrivateFile.write(data, to: url)
    }
}
