import SwiftUI
import AppKit
import UniformTypeIdentifiers
import AdmiralCore

/// Settings → Workspaces: the folders tabs are opened in, each under a name the New Session form
/// offers. Laid out like Settings → Profiles: a bordered list (name, folder, how many tabs are open
/// in it, a badge when the folder is gone) with `+`/`−` in its footer and drag to reorder, and the
/// selected workspace's card below it. Every edit saves as it is typed. A `workspace_*` bridge tool
/// changes the same store, and this pane follows it.
struct WorkspacesSettingsView: View {
    @Environment(\.accentStyle) private var accentStyle
    @EnvironmentObject private var model: AppModel
    @ObservedObject var store: WorkspaceStore
    @State private var selected: UUID?
    @State private var adding = false
    @State private var confirmingRemove: SavedWorkspace?
    @State private var dragging: UUID?
    @State private var pickingFolder = false
    /// The selected workspace's fields as typed. A valid edit is saved at once; an invalid one
    /// stays here, with the reason under the field, until it is fixed.
    @State private var nameDraft = ""
    @State private var folderDraft = ""
    @FocusState private var focus: Field?

    private enum Field { case name, folder }

    /// Opens with `selected` chosen (nil = the first); the probe draws a chosen one.
    init(store: WorkspaceStore, selected: UUID? = nil) {
        self.store = store
        _selected = State(initialValue: selected)
    }

    private var current: SavedWorkspace? { store.workspace(selected) }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                SettingsCard("Saved workspaces",
                             "The New Session menu lists them in this order. Drag a row to move it.") {
                    list
                }
                if let current { detail(current) }
            }
            .padding(20)
        }
        .onAppear {
            if current == nil { selected = store.workspaces.first?.id }
            syncDrafts()
        }
        // A workspace_* tool can add, rename or remove one while this pane is open.
        .onChange(of: store.workspaces) {
            if current == nil { selected = store.workspaces.first?.id }
            syncDrafts(keepFocused: true)
        }
        .onChange(of: selected) { syncDrafts() }
        .sheet(isPresented: $adding) {
            AddWorkspaceSheet(store: store) { selected = $0.id }
        }
        .sheet(item: $confirmingRemove) { workspace in
            ConfirmDeleteSheet(
                title: "Remove \u{201C}\(workspace.name)\u{201D}?",
                message: "New Session stops offering it. The folder \(workspace.folder) and any tabs open in it "
                    + "are not touched. You can add it again at any time.",
                confirmLabel: "Remove Workspace",
                onConfirm: {
                    let index = store.workspaces.firstIndex { $0.id == workspace.id } ?? 0
                    store.remove(workspace.id)
                    let rest = store.workspaces
                    selected = rest.isEmpty ? nil : rest[min(index, rest.count - 1)].id
                })
        }
        .fileImporter(isPresented: $pickingFolder, allowedContentTypes: [.folder],
                      allowsMultipleSelection: false) { result in
            guard case let .success(urls) = result, let url = urls.first, let id = selected else { return }
            folderDraft = SavedWorkspace.abbreviated(url.path)
            store.update(id, folder: url.path)
        }
    }

    /// Puts the selected workspace's saved values in the fields. `keepFocused` leaves the field
    /// being typed in alone, so a change from elsewhere never yanks text out from under the cursor.
    private func syncDrafts(keepFocused: Bool = false) {
        if !(keepFocused && focus == .name) { nameDraft = current?.name ?? "" }
        if !(keepFocused && focus == .folder) { folderDraft = current?.folder ?? "" }
    }

    // MARK: - List

    private var list: some View {
        let cwds = model.sessions.sessions.map(\.cwd)
        return BorderedList {
            if store.workspaces.isEmpty {
                VStack(spacing: 4) {
                    Image(systemName: "folder.badge.plus").font(.system(size: 22, weight: .light))
                        .foregroundStyle(Theme.secondaryText)
                    Text("No workspaces yet").font(.system(size: 12, weight: .medium))
                        .foregroundStyle(Theme.primaryText)
                    Text("Add the folders you open tabs in. New Session then offers them by name.")
                        .font(.system(size: 11)).foregroundStyle(Theme.secondaryText)
                }
                .frame(maxWidth: .infinity).padding(.vertical, 18)
                .accessibilityIdentifier("workspaces-empty")
            }
            ForEach(Array(store.workspaces.enumerated()), id: \.element.id) { index, workspace in
                if index > 0 { Divider().padding(.leading, 40) }
                row(workspace, tabs: workspace.openTabCount(cwds))
                    .opacity(dragging == workspace.id ? 0.4 : 1)
                    .onDrag {
                        dragging = workspace.id
                        return NSItemProvider(object: workspace.id.uuidString as NSString)
                    }
                    .onDrop(of: [.text], delegate: ReorderDropDelegate(
                        item: workspace.id, dragging: $dragging, move: { store.move($0, to: $1) }))
            }
        } footer: {
            ListFooterButton(symbol: "plus", help: "Add a workspace", id: "workspaces-add") { adding = true }
            ListFooterButton(symbol: "minus", help: "Remove the selected workspace", id: "workspaces-remove",
                             disabled: current == nil) { confirmingRemove = current }
            Spacer()
            if !store.workspaces.isEmpty {
                Text(store.workspaces.count == 1 ? "1 workspace" : "\(store.workspaces.count) workspaces")
                    .font(.system(size: 11)).foregroundStyle(Theme.secondaryText).padding(.trailing, 10)
            }
        }
    }

    private func row(_ workspace: SavedWorkspace, tabs: Int) -> some View {
        let exists = workspace.exists
        return Button { selected = workspace.id } label: {
            HStack(spacing: 10) {
                Image(systemName: "folder")
                    .font(.system(size: 14))
                    .foregroundStyle(exists ? accentStyle.color : Theme.busyAmber)
                    .frame(width: 18)
                VStack(alignment: .leading, spacing: 1) {
                    Text(workspace.name).font(.system(size: 13, weight: .medium))
                        .foregroundStyle(Theme.primaryText).lineLimit(1)
                    Text(workspace.folder).font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(Theme.secondaryText)
                        .lineLimit(1).truncationMode(.middle)
                        .help(workspace.expandedFolder)
                }
                Spacer(minLength: 8)
                if !exists { FolderNotFoundBadge() }
                Text(SavedWorkspace.tabCountText(tabs))
                    .font(.system(size: 11)).foregroundStyle(Theme.secondaryText)
                    .help(tabs == 0 ? "" : "Open tabs in this folder or inside it")
            }
            .padding(.horizontal, 12).padding(.vertical, 7)
            .background(selected == workspace.id ? Theme.rowSelection : Color.clear)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("workspaces-row-\(workspace.name)")
    }

    // MARK: - Detail

    private func detail(_ workspace: SavedWorkspace) -> some View {
        let nameProblem = store.nameProblem(nameDraft, except: workspace.id)
        let folderEdited = SavedWorkspace.abbreviated(folderDraft) != workspace.folder
        let folderProblem = folderEdited ? WorkspaceStore.folderProblem(folderDraft) : nil
        return SettingsCard(workspace.name, "") {
            Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 10, verticalSpacing: 8) {
                GridRow {
                    fieldLabel("Name")
                    VStack(alignment: .leading, spacing: 4) {
                        TextField("e.g. admiral", text: Binding(get: { nameDraft }, set: { text in
                            nameDraft = text
                            if store.nameProblem(text, except: workspace.id) == nil {
                                store.update(workspace.id, name: text)
                            }
                        }))
                        .textFieldStyle(.roundedBorder).font(.system(size: 12.5))
                        .focused($focus, equals: .name)
                        .accessibilityIdentifier("workspace-name")
                        if let nameProblem { InlineError(nameProblem.inlineMessage) }
                    }
                }
                GridRow {
                    fieldLabel("Folder")
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 8) {
                            TextField("~/path/to/project", text: Binding(get: { folderDraft }, set: { text in
                                folderDraft = text
                                if WorkspaceStore.folderProblem(text) == nil {
                                    store.update(workspace.id, folder: text)
                                }
                            }))
                            .textFieldStyle(.roundedBorder).font(.system(size: 12, design: .monospaced))
                            .focused($focus, equals: .folder)
                            .accessibilityIdentifier("workspace-folder")
                            Button("Choose\u{2026}") { pickingFolder = true }
                                .accessibilityIdentifier("workspace-choose")
                            Button("Show in Finder") {
                                NSWorkspace.shared.activateFileViewerSelecting(
                                    [URL(fileURLWithPath: workspace.expandedFolder)])
                            }
                            .buttonStyle(.plain)
                            .font(.system(size: 12))
                            .foregroundStyle(workspace.exists ? accentStyle.color : Theme.secondaryText.opacity(0.6))
                            .disabled(!workspace.exists)
                            .accessibilityIdentifier("workspace-show-in-finder")
                        }
                        if let folderProblem {
                            InlineError(folderProblem.inlineMessage)
                        } else if !workspace.exists {
                            Label("This folder is not on this Mac. New Session won\u{2019}t open tabs in it "
                                  + "until it is back, or you choose where it is now.",
                                  systemImage: "exclamationmark.triangle.fill")
                                .font(.system(size: 11)).foregroundStyle(Theme.busyAmber)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
            }
            VStack(alignment: .leading, spacing: 3) {
                Toggle(isOn: Binding(get: { workspace.trusted },
                                     set: { store.update(workspace.id, trusted: $0) })) {
                    Text("Trust in Claude Code").font(.system(size: 12))
                }
                .toggleStyle(.checkbox)
                .accessibilityIdentifier("workspace-trusted")
                Text("Tabs here skip \u{201C}Do you trust this folder?\u{201D}, under every profile. "
                     + "Changes save as you type.")
                    .font(.system(size: 10.5)).foregroundStyle(Theme.secondaryText)
                    .padding(.leading, 20)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.top, 4)
        }
    }

    private func fieldLabel(_ text: String) -> some View {
        Text(text).font(.system(size: 11, weight: .medium)).foregroundStyle(Theme.secondaryText)
            .frame(width: 56, alignment: .leading)
    }
}

// MARK: - Add Workspace

/// "Add Workspace": a folder (typed or chosen), the name filled in from it until you type your
/// own, and whether Claude Code trusts it. Checked as you type; Add Workspace saves it.
struct AddWorkspaceSheet: View {
    @ObservedObject var store: WorkspaceStore
    /// Called with the workspace just added (Settings selects it).
    let added: (SavedWorkspace) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var folder: String
    @State private var name: String
    /// The name was typed by hand: the folder no longer fills it in.
    @State private var nameEdited: Bool
    @State private var trusted = true
    @State private var picking = false
    @FocusState private var folderFocused: Bool

    /// Opens empty; the probe opens it filled in.
    init(store: WorkspaceStore, folder: String = "", name: String? = nil,
         added: @escaping (SavedWorkspace) -> Void = { _ in }) {
        self.store = store
        self.added = added
        _folder = State(initialValue: SavedWorkspace.abbreviated(folder))
        _name = State(initialValue: name ?? SavedWorkspace.defaultName(for: folder))
        _nameEdited = State(initialValue: name != nil)
    }

    /// The first thing wrong, shown under the fields once there is something to check.
    private var problem: WorkspaceError? {
        let typed = folder.trimmingCharacters(in: .whitespaces)
        if !typed.isEmpty, let p = WorkspaceStore.folderProblem(typed) { return p }
        if !name.trimmingCharacters(in: .whitespaces).isEmpty, let p = store.nameProblem(name) { return p }
        return nil
    }

    private var canAdd: Bool {
        !folder.trimmingCharacters(in: .whitespaces).isEmpty
            && !name.trimmingCharacters(in: .whitespaces).isEmpty && problem == nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Add Workspace").font(.system(size: 15, weight: .semibold))
            labeled("Folder") {
                HStack(spacing: 8) {
                    TextField("~/path/to/project", text: Binding(get: { folder }, set: { text in
                        folder = text
                        if !nameEdited { name = SavedWorkspace.defaultName(for: text) }
                    }))
                    .textFieldStyle(.plain).font(.system(size: 12, design: .monospaced))
                    .focused($folderFocused)
                    .onSubmit(submit)
                    .accessibilityIdentifier("workspace-add-folder")
                    Button("Choose\u{2026}") { picking = true }
                        .accessibilityIdentifier("workspace-add-choose")
                }
                .padding(.leading, 9).padding(.trailing, 6).padding(.vertical, 5)
            }
            VStack(alignment: .leading, spacing: 5) {
                labeled("Name") {
                    TextField("e.g. admiral", text: Binding(get: { name }, set: { name = $0; nameEdited = true }))
                        .textFieldStyle(.plain).font(.system(size: 12.5))
                        .onSubmit(submit)
                        .padding(.horizontal, 9).padding(.vertical, 7)
                        .accessibilityIdentifier("workspace-add-name")
                }
                Text("Filled in from the folder\u{2019}s name. Must be unique.")
                    .font(.system(size: 10.5)).foregroundStyle(Theme.secondaryText)
            }
            Toggle(isOn: $trusted) { Text("Trust in Claude Code").font(.system(size: 12)) }
                .toggleStyle(.checkbox)
                .help("Tabs here skip \u{201C}Do you trust this folder?\u{201D}, under every profile.")
                .accessibilityIdentifier("workspace-add-trusted")
            if let problem { InlineError(problem.inlineMessage).accessibilityIdentifier("workspace-add-error") }
            Spacer(minLength: 0)
            HStack(spacing: 8) {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Add Workspace", action: submit)
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
                    .disabled(!canAdd)
                    .accessibilityIdentifier("workspace-add-confirm")
            }
        }
        .padding(20)
        .frame(width: 440, height: 350)
        .background(Theme.contentBackground)
        .onAppear { folderFocused = folder.isEmpty }
        .fileImporter(isPresented: $picking, allowedContentTypes: [.folder], allowsMultipleSelection: false) { result in
            guard case let .success(urls) = result, let url = urls.first else { return }
            folder = SavedWorkspace.abbreviated(url.path)
            if !nameEdited { name = SavedWorkspace.defaultName(for: url.path) }
        }
    }

    private func submit() {
        guard canAdd else { return }
        if case let .success(workspace) = store.add(folder: folder, name: name, trusted: trusted) {
            added(workspace)
            dismiss()
        }
    }

    private func labeled<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 4) {
                Text(title).font(.system(size: 11, weight: .medium)).foregroundStyle(Theme.secondaryText)
                Text("*").font(.system(size: 11)).foregroundStyle(Theme.failureRed)
            }
            content()
                .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(Theme.chipBackground))
        }
    }
}

// MARK: - Building blocks

/// The amber "Folder not found" tag on a workspace whose folder is gone from this Mac.
struct FolderNotFoundBadge: View {
    var body: some View {
        Text("Folder not found")
            .font(.system(size: 10.5, weight: .semibold))
            .foregroundStyle(Theme.busyAmber)
            .padding(.horizontal, 6).padding(.vertical, 2)
            .overlay(RoundedRectangle(cornerRadius: 5).stroke(Theme.busyAmber.opacity(0.45)))
            .help("This folder does not exist on this Mac")
    }
}

/// A red line under a field saying what is wrong with it.
struct InlineError: View {
    let text: String
    init(_ text: String) { self.text = text }
    var body: some View {
        Label(text, systemImage: "exclamationmark.circle")
            .font(.system(size: 11)).foregroundStyle(Theme.failureRed)
            .fixedSize(horizontal: false, vertical: true)
    }
}
