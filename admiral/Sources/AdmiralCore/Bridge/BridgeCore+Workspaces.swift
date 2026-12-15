import Foundation

/// Settings → Workspaces over the bridge: list, add, update and remove the saved folders the New
/// Session form offers. Same store and the same checks as Settings (unique name, an existing
/// folder), so an open Settings pane shows the change at once.
extension BridgeCore {
    public func listWorkspaces() -> BridgeResult {
        guard let store = manager.workspaceStore else { return .failure("workspaces are unavailable here") }
        guard !store.workspaces.isEmpty else { return .success("[]") }
        // Written by hand so the keys keep the order the tool describes (JSONEncoder may not).
        let rows = store.workspaces.map {
            "  {\"name\": \(Self.jsonString($0.name)), \"folder\": \(Self.jsonString($0.folder)), "
                + "\"exists\": \($0.exists), \"trusted\": \($0.trusted)}"
        }
        return .success("[\n" + rows.joined(separator: ",\n") + "\n]")
    }

    /// `text` as a JSON string literal, quotes and escapes included.
    private static func jsonString(_ text: String) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: text,
                                                     options: [.fragmentsAllowed, .withoutEscapingSlashes])
        else { return "\"\"" }
        return String(decoding: data, as: UTF8.self)
    }

    public func addWorkspace(folder: String, name: String?, trusted: Bool?) -> BridgeResult {
        guard let store = manager.workspaceStore else { return .failure("workspaces are unavailable here") }
        switch store.add(folder: folder, name: name, trusted: trusted ?? true) {
        case let .success(w): return .success("Added \(w.name) \u{2192} \(w.folder)")
        case let .failure(e): return .failure(e.description)
        }
    }

    public func updateWorkspace(named name: String, newName: String?, folder: String?, trusted: Bool?) -> BridgeResult {
        guard let store = manager.workspaceStore else { return .failure("workspaces are unavailable here") }
        guard let current = store.workspace(named: name) else { return .failure(notFound(name, store)) }
        let rename = newName.flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 }
        let move = folder.flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 }
        switch store.update(current.id, name: rename, folder: move, trusted: trusted) {
        case let .success(w): return .success("Updated \(w.name) \u{2192} \(w.folder)")
        case let .failure(e): return .failure(e.description)
        }
    }

    public func removeWorkspace(named name: String) -> BridgeResult {
        guard let store = manager.workspaceStore else { return .failure("workspaces are unavailable here") }
        guard let current = store.workspace(named: name) else { return .failure(notFound(name, store)) }
        store.remove(current.id)
        return .success("Removed \(current.name)")
    }

    private func notFound(_ name: String, _ store: WorkspaceStore) -> String {
        let shown = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return WorkspaceError.notFound(shown.isEmpty ? "\u{201C}\u{201D}" : shown,
                                       available: store.workspaces.map(\.name)).description
    }
}
