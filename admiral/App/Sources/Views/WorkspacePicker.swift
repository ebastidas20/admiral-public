import SwiftUI
import AdmiralCore

/// The New form's Workspace field: the chosen workspace's name and folder (or "Other folder"),
/// opening `WorkspaceMenu`. Drawn by us rather than as a system pop-up so each entry can carry
/// its folder, a "last used" note and a "not found" state.
struct WorkspaceField: View {
    @Environment(\.accentStyle) private var accentStyle
    let workspace: SavedWorkspace?
    let open: Bool
    let toggle: () -> Void

    var body: some View {
        Button(action: toggle) {
            HStack(spacing: 9) {
                Image(systemName: "folder")
                    .font(.system(size: 13))
                    .foregroundStyle(workspace == nil ? Theme.secondaryText : accentStyle.color)
                if let workspace {
                    Text(workspace.name).font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(Theme.primaryText).lineLimit(1).layoutPriority(1)
                    Text(workspace.folder).font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(Theme.secondaryText).lineLimit(1).truncationMode(.middle)
                } else {
                    Text("Other folder").font(.system(size: 12.5, weight: .medium)).foregroundStyle(Theme.primaryText)
                }
                Spacer(minLength: 0)
                Image(systemName: "chevron.up.chevron.down")
                    .font(.system(size: 9, weight: .semibold)).foregroundStyle(Theme.secondaryText)
            }
            .padding(.horizontal, 9).padding(.vertical, 7)
            .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(Theme.chipBackground))
            .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous)
                .stroke(open ? accentStyle.color : Color.clear, lineWidth: 1))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(workspace?.expandedFolder ?? "Pick a saved workspace, or type a folder")
        .accessibilityIdentifier("new-session-workspace")
        .accessibilityValue(workspace?.name ?? "Other folder")
    }
}

/// One row of `WorkspaceMenu` the keyboard can land on.
enum WorkspaceMenuItem: Equatable {
    case workspace(UUID)
    case other
    case manage
}

/// The Workspace drop-down: every saved workspace (name, grey folder, a check on the chosen one,
/// "last used", a missing folder shown but not choosable), then Other folder… and Manage
/// Workspaces…. Arrow keys move, Return picks, Esc closes (the form's Cancel does that while it is open).
struct WorkspaceMenu: View {
    let workspaces: [SavedWorkspace]
    let current: UUID?
    let lastUsed: UUID?
    @Binding var highlight: WorkspaceMenuItem?
    let pick: (WorkspaceMenuItem) -> Void
    @FocusState private var focused: Bool

    /// Rows past this many scroll, so a long list never runs off the form.
    private static let visibleRows = 7
    private static let rowHeight: CGFloat = 28

    /// How tall the menu is for `count` workspaces: the header, the rows (at most `visibleRows`,
    /// or the one "None saved yet" line), the separator and the two commands, padding included.
    /// The form keeps this much room under the field, since the sheet's window clips the menu.
    static func height(count: Int) -> CGFloat {
        let rows = CGFloat(max(1, min(count, visibleRows)))
        return 10 + 20 + 4 + rows * (rowHeight + 1) + 9 + 2 * rowHeight + 2
    }

    /// What the arrow keys walk: the workspaces that can open, then the two commands.
    private var choosable: [WorkspaceMenuItem] {
        workspaces.filter(\.exists).map { .workspace($0.id) } + [.other, .manage]
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            Text("Workspaces")
                .font(.system(size: 10.5, weight: .semibold)).foregroundStyle(Theme.secondaryText)
                .padding(.horizontal, 8).padding(.top, 4).padding(.bottom, 3)
            if workspaces.isEmpty {
                Text("None saved yet")
                    .font(.system(size: 12)).foregroundStyle(Theme.secondaryText)
                    .padding(.horizontal, 28).frame(height: Self.rowHeight)
            } else if workspaces.count > Self.visibleRows {
                ScrollView { rows }
                    .frame(height: CGFloat(Self.visibleRows) * (Self.rowHeight + 1))
            } else {
                rows
            }
            Rectangle().fill(Theme.menuBorder).frame(height: 1)
                .padding(.horizontal, 6).padding(.vertical, 4)
            command(.other, "Other folder\u{2026}", shortcut: "\u{2318}O", id: "new-session-other-folder")
            command(.manage, "Manage Workspaces\u{2026}", shortcut: nil, id: "new-session-manage-workspaces")
        }
        .padding(5)
        .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(Theme.menuBackground))
        .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).stroke(Theme.menuBorder))
        .shadow(color: .black.opacity(0.35), radius: 14, y: 8)
        .focusable()
        .focusEffectDisabled()
        .focused($focused)
        .onAppear { focused = true }
        .onKeyPress(.downArrow) { step(1) }
        .onKeyPress(.upArrow) { step(-1) }
        .onKeyPress(.return) {
            guard let highlight else { return .ignored }
            pick(highlight)
            return .handled
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("new-session-workspace-menu")
    }

    private var rows: some View {
        VStack(spacing: 1) {
            ForEach(workspaces) { row($0) }
        }
    }

    private func step(_ delta: Int) -> KeyPress.Result {
        let items = choosable
        guard !items.isEmpty else { return .ignored }
        let at = highlight.flatMap { items.firstIndex(of: $0) }
        let next = at.map { ($0 + delta + items.count) % items.count } ?? (delta > 0 ? 0 : items.count - 1)
        highlight = items[next]
        return .handled
    }

    private func row(_ workspace: SavedWorkspace) -> some View {
        let item = WorkspaceMenuItem.workspace(workspace.id)
        let exists = workspace.exists
        let lit = exists && highlight == item
        let note = !exists ? "not found" : workspace.id == lastUsed ? "last used" : ""
        return Button { pick(item) } label: {
            HStack(spacing: 8) {
                Image(systemName: "checkmark").font(.system(size: 10, weight: .bold))
                    .opacity(workspace.id == current ? 1 : 0).frame(width: 12)
                Text(workspace.name).font(.system(size: 12.5, weight: .medium))
                    .lineLimit(1).truncationMode(.tail)
                    .frame(width: 118, alignment: .leading)
                Text(workspace.folder).font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(lit ? Color.white.opacity(0.85) : Theme.secondaryText.opacity(exists ? 1 : 0.7))
                    .lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 6)
                if !note.isEmpty {
                    Text(note).font(.system(size: 10.5))
                        .foregroundStyle(lit ? Color.white.opacity(0.85) : Theme.secondaryText.opacity(exists ? 1 : 0.7))
                }
            }
            .foregroundStyle(lit ? Color.white : exists ? Theme.primaryText : Theme.secondaryText.opacity(0.8))
            .padding(.horizontal, 8)
            .frame(height: Self.rowHeight)
            .background(RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(lit ? Color(nsColor: .selectedContentBackgroundColor) : Color.clear))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!exists)
        .onHover { inside in if inside && exists { highlight = item } }
        .help(exists ? workspace.expandedFolder : "\(workspace.expandedFolder) is not on this Mac")
        .accessibilityIdentifier("new-session-workspace-item-\(workspace.name)")
    }

    private func command(_ item: WorkspaceMenuItem, _ title: String, shortcut: String?, id: String) -> some View {
        let lit = highlight == item
        return Button { pick(item) } label: {
            HStack(spacing: 8) {
                Color.clear.frame(width: 12, height: 1)
                Text(title).font(.system(size: 12.5))
                Spacer(minLength: 6)
                if let shortcut {
                    Text(shortcut).font(.system(size: 11))
                        .foregroundStyle(lit ? Color.white.opacity(0.85) : Theme.secondaryText)
                }
            }
            .foregroundStyle(lit ? Color.white : Theme.primaryText)
            .padding(.horizontal, 8)
            .frame(height: Self.rowHeight)
            .background(RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(lit ? Color(nsColor: .selectedContentBackgroundColor) : Color.clear))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { inside in if inside { highlight = item } }
        .accessibilityIdentifier(id)
    }
}

/// The Workspace field's bottom edge in the form, so the form can keep room for the menu under it.
struct WorkspaceFieldBottom: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = max(value, nextValue()) }
}

/// Where the Workspace field sits, so the form can hang its menu just below it, over everything.
struct WorkspaceFieldAnchor: PreferenceKey {
    static let defaultValue: Anchor<CGRect>? = nil
    static func reduce(value: inout Anchor<CGRect>?, nextValue: () -> Anchor<CGRect>?) {
        value = nextValue() ?? value
    }
}
