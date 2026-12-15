import SwiftUI
import UniformTypeIdentifiers
import AdmiralCore

/// The shared New Claude Code / New Bash form: name the session and choose where it opens.
/// `model.newSessionMode` decides which kind is created. A "New Bash" just opens a plain `zsh`
/// login shell in the folder. A claude or bash tab on this Mac picks a saved **workspace**
/// (Settings → Workspaces) from the Workspace menu, starting on the last one used, or an
/// **Other folder** typed or chosen — which can be saved as a workspace on Create. With none
/// saved it opens on Other folder. A claude session can instead run on a configured ACP agent
/// (the agent picker): its folder is the agent's own field, and the CC Switch model does not
/// apply — the agent brings its own.
struct NewTerminalForm: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.dismiss) private var dismiss

    @State private var agentName = ""
    /// The Other folder path (and an ACP agent's folder).
    @State private var folder = "~/"
    @State private var picking = false
    /// The chosen workspace; nil = Other folder.
    @State private var workspaceID: UUID?
    @State private var menuOpen: Bool
    @State private var menuHighlight: WorkspaceMenuItem?
    /// Other folder: add it to Settings → Workspaces when the tab is created.
    @State private var saveAsWorkspace = true
    /// Where the Workspace field ends (form coordinates); the form keeps the menu's height below it.
    @State private var workspaceFieldBottom: CGFloat = 0
    private static let space = "new-session-form"
    /// What `init` was given: a folder to start on instead of the last-used workspace.
    private let startFolder: String?
    /// Off = this tab talks to Anthropic exactly as before. On = it launches on `provider`,
    /// and on that alone: no other tab, running or future, is touched.
    @State private var useCustomModel = false
    /// Starts at the Settings → Sessions choice; the chevron lets this one tab deviate.
    @State private var providerID: String?
    @State private var showingProviderPicker = false
    /// Starts at the Settings → Bridge & API "new tabs are scratch" choice.
    @State private var scratch = false
    /// Settings → Agents, read when the form opens; nil choice = Claude Code on this Mac.
    @State private var agents: [AcpAgentConfig] = []
    @State private var agentID: UUID?
    /// Import sessions…: nil = not asked; the list once the agent answered.
    @State private var imported: [(acpSessionID: String, title: String?)]?
    /// Settings → Profiles, read when the form opens; nil = the default profile (preselected).
    @State private var profiles: [ClaudeProfile] = []
    @State private var profileSlug: String?
    /// Picked by hand (or given to `init`). Until then the picker follows the folder: the profile
    /// marked in Settings as used when none is chosen, where its folders allow, else default.
    @State private var profileChosen = false
    @State private var importing = false
    @FocusState private var nameFocused: Bool

    /// Opens on the default profile (nil) and the last-used workspace unless told otherwise —
    /// the probe draws a chosen profile, a given folder (its workspace, if it is one, else Other
    /// folder), and the menu open.
    init(profile: String? = nil, folder: String? = nil, menuOpen: Bool = false) {
        _profileSlug = State(initialValue: profile)
        _profileChosen = State(initialValue: profile != nil)
        _folder = State(initialValue: folder.map(SavedWorkspace.abbreviated) ?? "~/")
        _menuOpen = State(initialValue: menuOpen)
        startFolder = folder
    }

    private var isBash: Bool { model.newSessionMode == .bash }
    private var agent: AcpAgentConfig? { isBash ? nil : agents.first { $0.id == agentID } }

    /// A plain shell carries no `--settings` file, so there is nothing to inject a provider
    /// through — the control belongs to claude sessions only.
    private var canUseCustomModel: Bool { !isBash && agent == nil && !model.ccSwitchProviders.isEmpty }
    private var provider: CCSwitchProvider? { model.ccSwitchProvider(id: providerID) }

    private var store: WorkspaceStore { model.workspaceStore }
    /// A claude or bash tab on this Mac picks a workspace; an ACP agent keeps its folder field.
    private var usesWorkspaces: Bool { agent == nil }
    private var workspace: SavedWorkspace? { usesWorkspaces ? store.workspace(workspaceID) : nil }

    private var expandedFolder: String { workspace?.expandedFolder ?? (folder as NSString).expandingTildeInPath }

    /// Other folder's "Save as workspace" offer: the name it would get, and why it can't be
    /// offered (the folder is saved already, or that name is taken).
    private var saveName: String { SavedWorkspace.defaultName(for: folder) }
    private var alreadySaved: SavedWorkspace? { folderValid ? store.workspace(forFolder: expandedFolder) : nil }
    private var canSaveWorkspace: Bool {
        workspace == nil && usesWorkspaces && folderValid && alreadySaved == nil && !isHomeFolder
            && !saveName.isEmpty && store.nameProblem(saveName) == nil
    }
    /// Other folder still on the home folder: nothing chosen yet, so nothing is offered to save.
    private var isHomeFolder: Bool {
        SavedWorkspace.normalizedFolder(expandedFolder)
            == SavedWorkspace.normalizedFolder(FileManager.default.homeDirectoryForCurrentUser.path)
    }
    /// The folder is a path on this Mac: a claude/bash tab, or an ACP agent that runs here.
    private var folderIsOnMac: Bool { agent.map { $0.workspace == .thisMac } ?? true }
    /// The folder as an ACP tab gets it: `~` expanded only when the agent runs on this Mac.
    private var agentFolder: String {
        (folderIsOnMac ? expandedFolder : folder).trimmingCharacters(in: .whitespaces)
    }
    private var folderValid: Bool {
        // An agent's folder may be on its side (elsewhere), so only its shape is checked.
        if agent != nil { return agentFolder.hasPrefix("/") }
        var isDir: ObjCBool = false
        return FileManager.default.fileExists(atPath: expandedFolder, isDirectory: &isDir) && isDir.boolValue
    }
    /// A profile runs claude on this Mac, so a bash tab or an ACP agent's tab has none to pick.
    /// Shown even with only the default profile, so where to choose one is never hidden.
    private var offersProfiles: Bool { !isBash && agent == nil }
    private var chosenProfile: ClaudeProfile? {
        offersProfiles ? profiles.first { $0.slug == profileSlug } : nil
    }
    /// Why the chosen profile will not open in this folder; nil when it will.
    private var profileRefusal: String? {
        folderValid ? chosenProfile?.refusal(cwd: expandedFolder) : nil
    }
    private var canCreate: Bool {
        !agentName.trimmingCharacters(in: .whitespaces).isEmpty && folderValid && profileRefusal == nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(isBash ? "New Bash" : agent.map { "New \($0.name) Session" } ?? "New Claude Code")
                .font(.system(size: 15, weight: .semibold))
            if !isBash && !agents.isEmpty { agentPicker }

            labeled("Name", required: true) {
                TextField(isBash ? "e.g. shell" : "e.g. worker-1", text: $agentName)
                    .textFieldStyle(.plain).focused($nameFocused)
                    .onSubmit { if canCreate { create() } }
                    .accessibilityIdentifier("new-session-name")
            }
            if usesWorkspaces {
                workspaceSection
            } else {
                labeled(folderIsOnMac ? "Folder" : "Folder, as the agent sees it", required: true) {
                    HStack(spacing: 8) {
                        TextField("/path/to/project", text: $folder).textFieldStyle(.plain)
                        if folderIsOnMac { Button("Choose…") { picking = true } }
                    }
                }
                if !folder.isEmpty && !folderValid {
                    Text("Must be an absolute path")
                        .font(.system(size: 11)).foregroundStyle(.red)
                }
            }
            if offersProfiles { profilePicker }
            if profileRefusal != nil, let profile = chosenProfile {
                let folders = profile.allowedFolders.map { ($0 as NSString).abbreviatingWithTildeInPath }
                let names = profile.allowedFolders.map { ($0 as NSString).lastPathComponent }
                Label(folders.isEmpty
                        ? "\(profile.slug) has no folders yet — add one in Settings → Profiles."
                        : "\(profile.slug) opens only in \(names.joined(separator: ", ")). Choose one of those folders or another profile.",
                      systemImage: "lock.fill")
                    .font(.system(size: 11)).foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
                    .help(folders.joined(separator: "\n"))
                    .accessibilityIdentifier("new-session-profile-refusal")
            }
            if canUseCustomModel { customModelRow }
            VStack(alignment: .leading, spacing: 3) {
                Toggle(isOn: $scratch) {
                    Text("Scratch tab").font(.system(size: 12))
                }
                .toggleStyle(.checkbox)
                .accessibilityIdentifier("new-session-scratch")
                Text("Small row at the bottom of the sidebar, not restored on relaunch, closed after "
                     + "\(model.scratchTabIdleMinutes) min idle once its goals are done. Promote it to keep it.")
                    .font(.system(size: 10))
                    .foregroundStyle(Theme.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if let agent, model.acpListsSessions(agent) != false { importSection(agent) }

            Spacer(minLength: 0)
            HStack {
                Spacer()
                // Esc closes the workspace menu first, then the form.
                Button("Cancel") { if menuOpen { menuOpen = false } else { dismiss() } }
                    .keyboardShortcut(.cancelAction)
                Button("Create") { create() }
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
                    .disabled(!canCreate)
                    .accessibilityIdentifier("new-session-create")
            }
        }
        .coordinateSpace(name: Self.space)
        // The sheet's window clips anything past its edge, so the form is always tall enough for
        // the Workspace menu to open in full under its field — measured, so it never jumps on open.
        .frame(minHeight: usesWorkspaces && workspaceFieldBottom > 0
               ? workspaceFieldBottom + 4 + WorkspaceMenu.height(count: store.workspaces.count) : nil,
               alignment: .top)
        .onPreferenceChange(WorkspaceFieldBottom.self) { workspaceFieldBottom = $0 }
        .padding(20)
        .frame(width: 460)
        .background(Theme.contentBackground)
        // ⌘O: Other folder…, from anywhere in the form, as the menu says.
        .background {
            if usesWorkspaces {
                Button("") { pickMenuItem(.other) }
                    .keyboardShortcut("o", modifiers: .command)
                    .opacity(0).allowsHitTesting(false).accessibilityHidden(true)
            }
        }
        .overlayPreferenceValue(WorkspaceFieldAnchor.self) { anchor in
            GeometryReader { proxy in
                if menuOpen, usesWorkspaces, let anchor {
                    let field = proxy[anchor]
                    ZStack(alignment: .topLeading) {
                        // A click anywhere else closes the menu, as a system menu does.
                        Color.clear.contentShape(Rectangle()).onTapGesture { menuOpen = false }
                        WorkspaceMenu(workspaces: store.workspaces, current: workspaceID,
                                      lastUsed: store.lastUsedID, highlight: $menuHighlight,
                                      pick: pickMenuItem)
                            .frame(width: field.width)
                            .offset(x: field.minX, y: field.maxY + 4)
                    }
                }
            }
        }
        .onChange(of: menuOpen) {
            if menuOpen { menuHighlight = workspaceID.map(WorkspaceMenuItem.workspace) }
        }
        .onChange(of: workspaceID) { followFallback() }
        .onAppear {
            nameFocused = true
            // CC Switch is edited next door while Admiral runs, so the list is read when the
            // form opens, not once at launch. The Settings choice is the starting point.
            model.refreshCCSwitchProviders()
            providerID = model.launchOptionsStore.load().providerID
            scratch = model.scratchByDefault
            agents = model.acpAgents
            profiles = model.claudeProfiles
            if let slug = profileSlug, !profiles.contains(where: { $0.slug == slug }) { profileSlug = nil }
            startOnWorkspace()
            followFallback()
            if !isBash, let start = model.acpAgentStore.defaultAgent() {
                agentID = start.id
                folder = start.cwd
            }
        }
        .onChange(of: agentID) {
            imported = nil
            folder = agent?.cwd ?? "~/"
        }
        .onChange(of: folder) { followFallback() }
        .fileImporter(isPresented: $picking, allowedContentTypes: [.folder], allowsMultipleSelection: false) { result in
            if case let .success(urls) = result, let url = urls.first {
                folder = folderIsOnMac ? SavedWorkspace.abbreviated(url.path) : url.path
            }
        }
    }

    /// The provider's name rides on the checkbox itself, so you know what you are about to
    /// launch without opening Settings. The chevron deviates for this tab only.
    @ViewBuilder
    private var customModelRow: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                Toggle(isOn: $useCustomModel) {
                    Text("Use custom model")
                        .font(.system(size: 12))
                }
                .toggleStyle(.checkbox)
                .accessibilityIdentifier("new-session-custom-model")

                if let provider {
                    Text("— \(provider.name)")
                        .font(.system(size: 12))
                        .foregroundStyle(useCustomModel ? Theme.primaryText : Theme.secondaryText)
                        .lineLimit(1)
                }
                Button {
                    showingProviderPicker.toggle()
                } label: {
                    Image(systemName: "chevron.down").font(.system(size: 9, weight: .semibold))
                }
                .buttonStyle(.plain)
                .foregroundStyle(Theme.secondaryText)
                .help("Use a different CC Switch config for this tab")
                .accessibilityIdentifier("new-session-provider-chevron")
                .popover(isPresented: $showingProviderPicker, arrowEdge: .bottom) {
                    VStack(alignment: .leading, spacing: 2) {
                        ForEach(model.ccSwitchProviders) { candidate in
                            Button {
                                providerID = candidate.id
                                useCustomModel = true
                                showingProviderPicker = false
                            } label: {
                                HStack(spacing: 6) {
                                    Image(systemName: candidate.id == providerID ? "checkmark" : "")
                                        .font(.system(size: 9, weight: .bold)).frame(width: 10)
                                    Text(candidate.name).font(.system(size: 12))
                                    Spacer(minLength: 0)
                                }
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(10).frame(minWidth: 220)
                }
                Spacer(minLength: 0)
            }
            if useCustomModel, let url = provider?.baseURL {
                Text("→ \(url)")
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(Theme.secondaryText)
                    .lineLimit(1)
            }
        }
    }

    // MARK: - Workspace

    /// The Workspace menu field and, on Other folder, the path, Choose… and the offer to save it.
    private var workspaceSection: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 4) {
                Text("Workspace").font(.system(size: 11, weight: .medium)).foregroundStyle(Theme.secondaryText)
                Text("*").font(.system(size: 11)).foregroundStyle(.red)
            }
            WorkspaceField(workspace: workspace, open: menuOpen) { menuOpen.toggle() }
                .anchorPreference(key: WorkspaceFieldAnchor.self, value: .bounds) { $0 }
                .background(GeometryReader { g in
                    Color.clear.preference(key: WorkspaceFieldBottom.self, value: g.frame(in: .named(Self.space)).maxY)
                })
            if workspace == nil { otherFolder }
        }
    }

    @ViewBuilder private var otherFolder: some View {
        HStack(spacing: 8) {
            TextField("~/path/to/project", text: $folder)
                .textFieldStyle(.plain).font(.system(size: 12, design: .monospaced))
                .accessibilityIdentifier("new-session-folder")
            Button("Choose\u{2026}") { picking = true }
                .accessibilityIdentifier("new-session-choose-folder")
        }
        .padding(.leading, 9).padding(.trailing, 6).padding(.vertical, 5)
        .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(Theme.chipBackground))
        if !folder.isEmpty && !folderValid {
            Text("Not a folder: \(expandedFolder)")
                .font(.system(size: 11)).foregroundStyle(.red)
                .accessibilityIdentifier("new-session-folder-error")
        } else if let alreadySaved {
            Text("Saved as \u{201C}\(alreadySaved.name)\u{201D} \u{2014} it is in the Workspace menu.")
                .font(.system(size: 10.5)).foregroundStyle(Theme.secondaryText)
        } else if isHomeFolder {
            // Nothing picked yet (the empty state starts here): say what to do, offer nothing to save.
            Text(store.workspaces.isEmpty
                 ? "Type or choose a folder. Save it as a workspace to pick it by name next time."
                 : "Type or choose a folder, or pick a workspace from the menu above.")
                .font(.system(size: 10.5)).foregroundStyle(Theme.secondaryText)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("new-session-folder-hint")
        } else if folderValid, !saveName.isEmpty {
            VStack(alignment: .leading, spacing: 3) {
                Toggle(isOn: Binding(get: { saveAsWorkspace && canSaveWorkspace },
                                     set: { saveAsWorkspace = $0 })) {
                    Text("Save as workspace \u{201C}\(saveName)\u{201D}").font(.system(size: 12)).lineLimit(1)
                }
                .toggleStyle(.checkbox)
                .disabled(!canSaveWorkspace)
                .accessibilityIdentifier("new-session-save-workspace")
                Text(canSaveWorkspace
                     ? "Adds it to Settings \u{2192} Workspaces when you press Create."
                     : "A workspace named \u{201C}\(saveName)\u{201D} already exists. Add this folder in "
                        + "Settings \u{2192} Workspaces under another name.")
                    .font(.system(size: 10.5)).foregroundStyle(Theme.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.leading, 20)
            }
            .padding(.top, 2)
        }
    }

    /// The last-used workspace, or — when `init` was given a folder — that folder's workspace,
    /// else Other folder on it. None saved (or none that exists) = Other folder.
    private func startOnWorkspace() {
        if let startFolder {
            let match = store.workspace(forFolder: (startFolder as NSString).expandingTildeInPath)
            workspaceID = match?.exists == true ? match?.id : nil
        } else {
            workspaceID = store.startingWorkspace?.id
        }
    }

    private func pickMenuItem(_ item: WorkspaceMenuItem) {
        menuOpen = false
        switch item {
        case let .workspace(id):
            guard store.workspace(id)?.exists == true else { return }
            workspaceID = id
        case .other:
            // Other folder starts on the workspace's folder, so a sibling is a short edit away.
            if let workspace { folder = workspace.folder + "/" }
            workspaceID = nil
        case .manage:
            dismiss()
            model.openSettings(.workspaces)
        }
    }

    /// Until a profile is picked by hand, the one Settings marks as used when none is chosen —
    /// where its folders allow this folder — else the default login (`ClaudeProfiles.resolve`,
    /// the same rule an MCP commission with no profile follows).
    private func followFallback() {
        guard !profileChosen else { return }
        profileSlug = ClaudeProfiles.resolve(nil, cwd: expandedFolder, among: profiles)
    }

    /// The Claude account this tab bills: the default one, or one of Settings → Profiles.
    private var profilePicker: some View {
        let account = ClaudeProfiles.account(slug: profileSlug, defaultHome: model.sessions.claudeHome)
        let followsFallback = !profileChosen && profileSlug != nil
        return VStack(alignment: .leading, spacing: 5) {
            labeled("Profile", required: false) {
                HStack(spacing: 8) {
                    ProfileAvatar(slug: profileSlug, size: 18)
                    Picker("", selection: Binding(get: { profileSlug },
                                                  set: { profileSlug = $0; profileChosen = true })) {
                        Text("default").tag(String?.none)
                        ForEach(profiles) { Text($0.slug).tag(String?.some($0.slug)) }
                    }
                    .labelsHidden()
                    .pickerStyle(.menu)
                    .accessibilityIdentifier("new-session-profile")
                    Button("Manage\u{2026}") {
                        dismiss()
                        model.openSettings(.profiles)
                    }
                    .controlSize(.small)
                    .accessibilityIdentifier("new-session-manage-profiles")
                    Spacer(minLength: 0)
                }
            }
            Group {
                if let account {
                    Text((followsFallback ? "Used for this folder by default · " : "")
                         + "Bills \(account.email)\(account.organization.map { " · \($0)" } ?? "")")
                        .foregroundStyle(Theme.secondaryText)
                } else if profileSlug != nil {
                    Text("Not signed in yet — claude asks you to log in when the tab opens.")
                        .foregroundStyle(.orange)
                } else if profiles.isEmpty {
                    Text("Add profiles for other Claude accounts in Settings → Profiles.")
                        .foregroundStyle(Theme.secondaryText)
                }
            }
            .font(.system(size: 10.5))
            .lineLimit(1).truncationMode(.middle)
            .accessibilityIdentifier("new-session-profile-account")
        }
    }

    /// "Claude Code (this Mac)" — today's PTY tab — or one of Settings → Agents.
    private var agentPicker: some View {
        labeled("Agent", required: false) {
            Picker("", selection: $agentID) {
                Text("Claude Code (this Mac)").tag(UUID?.none)
                ForEach(agents) { Text($0.name).tag(UUID?.some($0.id)) }
            }
            .labelsHidden()
            .pickerStyle(.menu)
            .accessibilityIdentifier("new-session-agent")
        }
    }

    /// Import sessions…: the agent's sessions in its folder that no tab holds yet; Open
    /// restores one in a new tab (or selects the tab that holds it, if one opened since).
    @ViewBuilder
    private func importSection(_ agent: AcpAgentConfig) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Button("Import Sessions\u{2026}") { loadImports(agent) }
                    .disabled(importing)
                    .accessibilityIdentifier("new-session-import")
                if importing { ProgressView().controlSize(.small) }
                Spacer()
            }
            if let imported {
                if imported.isEmpty {
                    Text("No sessions to import in \(agent.cwd).")
                        .font(.system(size: 11)).foregroundStyle(Theme.secondaryText)
                } else {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 4) {
                            ForEach(imported, id: \.acpSessionID) { entry in
                                HStack(spacing: 8) {
                                    Text(entry.title ?? entry.acpSessionID)
                                        .font(.system(size: 12)).lineLimit(1).truncationMode(.tail)
                                    Spacer(minLength: 6)
                                    Button("Open") {
                                        model.openImportedACP(agent: agent, acpSessionID: entry.acpSessionID,
                                                              title: entry.title)
                                        dismiss()
                                    }
                                    .controlSize(.small)
                                }
                            }
                        }
                    }
                    .frame(maxHeight: 140)
                }
            }
        }
    }

    private func loadImports(_ agent: AcpAgentConfig) {
        importing = true
        Task {
            imported = await model.sessions.importACPSessions(agent: agent)
            importing = false
        }
    }

    private func create() {
        if let agent {
            model.newACPSession(agent: agent, name: agentName, cwd: agentFolder, scratch: scratch)
            dismiss()
            return
        }
        // A workspace saved here is saved before the tab opens, so its trust holds for this tab.
        if let workspace {
            store.markUsed(workspace.id)
        } else if canSaveWorkspace, saveAsWorkspace,
                  case let .success(saved) = store.add(folder: expandedFolder, name: saveName) {
            store.markUsed(saved.id)
        }
        model.newSession(
            name: agentName, cwd: expandedFolder,
            provider: useCustomModel ? provider : nil,
            scratch: scratch,
            claudeProfile: chosenProfile?.slug
        )
        dismiss()
    }

    @ViewBuilder
    private func labeled<Content: View>(
        _ title: String, required: Bool, @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 4) {
                Text(title).font(.system(size: 11, weight: .medium)).foregroundStyle(Theme.secondaryText)
                if required { Text("*").font(.system(size: 11)).foregroundStyle(.red) }
            }
            content()
                .padding(.horizontal, 9).padding(.vertical, 7)
                .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(Theme.chipBackground))
        }
    }
}
