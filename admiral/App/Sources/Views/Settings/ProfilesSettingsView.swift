import SwiftUI
import AppKit
import AdmiralCore

/// Settings → Profiles: the Claude accounts tabs can run under, laid out like System Settings —
/// a bordered list of profiles (who each is signed in as, where it may open) with `+`/`−` in its
/// footer, and the selected profile's details below it. The default profile is `~/.claude` with
/// today's login; every other one is its own config dir (`~/.claude-<slug>`), handed to claude as
/// `CLAUDE_CONFIG_DIR`. A profile can be held to a list of folders, and then no tab — New form,
/// schedule, MCP `commission`, restore, reload, fork — opens under it anywhere else.
struct ProfilesSettingsView: View {
    @Environment(\.accentStyle) private var accentStyle
    @EnvironmentObject private var model: AppModel
    @State private var profiles: [ClaudeProfile] = []
    /// nil = the default profile.
    @State private var selected: String?
    @State private var selectedFolder: String?
    @State private var addingProfile = false
    @State private var confirmingRemove: ClaudeProfile?
    @State private var pickingFolder = false
    @State private var loginError: String?
    /// The selected profile's description as typed; every edit is saved as it happens.
    @State private var descriptionDraft = ""
    @FocusState private var editingDescription: Bool

    /// Opens with `selected` chosen (nil = the default profile); the probe draws a chosen one.
    init(selected: String? = nil) {
        _selected = State(initialValue: selected)
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                SettingsCard("Accounts",
                             "Run tabs on different Claude subscriptions side by side. Choose a tab's "
                                 + "profile when you create it; its name leads the tab's status bar.") {
                    profileList
                }
                detail
                sharingCard
            }
            .padding(20)
        }
        .onAppear(perform: reload)
        // A profile_* bridge tool can change the list while this pane is open.
        .onChange(of: model.claudeProfiles) { reload() }
        .onChange(of: selected) { descriptionDraft = current?.description ?? "" }
        .sheet(isPresented: $addingProfile) {
            NewProfileSheet(existing: Set(profiles.map(\.slug))) { slug, description in
                if let error = model.addClaudeProfile(slug, description: description) { return error }
                reload()
                selected = slug
                return nil
            }
        }
        .sheet(item: $confirmingRemove) { profile in
            ConfirmDeleteSheet(
                title: "Remove \u{201C}\(profile.slug)\u{201D}?",
                message: "New tabs can no longer choose it. Its folder (~/.claude-\(profile.slug)) and its "
                    + "login stay on this Mac, and tabs already running on it keep running. Adding the "
                    + "same name again picks them back up.",
                confirmLabel: "Remove Profile",
                onConfirm: {
                    model.removeClaudeProfile(profile.slug)
                    selected = nil
                    reload()
                })
        }
        .fileImporter(isPresented: $pickingFolder, allowedContentTypes: [.folder],
                      allowsMultipleSelection: true) { result in
            guard case let .success(urls) = result, var profile = current else { return }
            for url in urls where !profile.allowedFolders.contains(url.path) {
                profile.allowedFolders.append(url.path)
            }
            save(profile)
        }
    }

    private var current: ClaudeProfile? { selected.flatMap { s in profiles.first { $0.slug == s } } }

    private func reload() {
        profiles = model.claudeProfiles
        if let selected, !profiles.contains(where: { $0.slug == selected }) { self.selected = nil }
        if !editingDescription { descriptionDraft = current?.description ?? "" }
    }

    /// The description field: shows the draft, and saves each edit onto the selected profile.
    private var descriptionBinding: Binding<String> {
        Binding(get: { descriptionDraft }, set: { text in
            descriptionDraft = text
            if let slug = selected { model.setClaudeProfileDescription(slug, text) }
        })
    }

    private func save(_ profile: ClaudeProfile) {
        model.updateClaudeProfile(profile)
        reload()
    }

    /// Swatches plus the system picker. The pick colors the profile's avatar and the corner cut on
    /// every tab running under it; saved at once.
    private func colorPicker(_ profile: ClaudeProfile) -> some View {
        let shown = ProfileColor.color(of: profile)
        let shownHex = shown.hexString
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 10) {
                ForEach(ProfileColor.swatches, id: \.self) { hex in
                    let picked = shownHex.caseInsensitiveCompare(hex) == .orderedSame
                    Button { setColor(profile.slug, hex) } label: {
                        Circle().fill(Color(hexString: hex) ?? accentStyle.color)
                            .frame(width: 20, height: 20)
                            .overlay(Circle().strokeBorder(Theme.bubbleBorder, lineWidth: 0.5))
                            .overlay(Circle().strokeBorder(Theme.primaryText.opacity(picked ? 0.65 : 0), lineWidth: 2)
                                .padding(-3))
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .help(hex)
                    .accessibilityIdentifier("profile-color-\(hex.dropFirst())")
                }
                CustomColorSwatch(current: shown,
                                  isCustom: !ProfileColor.swatches.contains {
                                      $0.caseInsensitiveCompare(shownHex) == .orderedSame }) {
                    setColor(profile.slug, $0.hexString)
                }
                .help("Pick any color")
                .accessibilityIdentifier("profile-color-custom")
                Spacer()
            }
            Text("Marks this profile's avatar and the top-left corner of every tab running under it.")
                .font(.system(size: 11)).foregroundStyle(Theme.secondaryText)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func setColor(_ slug: String, _ hex: String) {
        model.setClaudeProfileColor(slug, hex)
        reload()
    }

    private func account(_ slug: String?) -> ClaudeProfiles.Account? {
        ClaudeProfiles.account(slug: slug, defaultHome: model.sessions.claudeHome)
    }

    private func configPath(_ slug: String?) -> String {
        slug.map { "~/.claude-\($0)" } ?? "~/.claude"
    }

    // MARK: - List

    private var profileList: some View {
        BorderedList {
            profileRow(nil)
            ForEach(profiles) { profile in
                Divider().padding(.leading, 52)
                profileRow(profile)
            }
        } footer: {
            ListFooterButton(symbol: "plus", help: "Add a profile", id: "profiles-add") { addingProfile = true }
            ListFooterButton(symbol: "minus", help: "Remove the selected profile", id: "profiles-remove",
                             disabled: current == nil) { confirmingRemove = current }
            Spacer()
            Text(profiles.isEmpty ? "Only the default profile" : "\(profiles.count + 1) profiles")
                .font(.system(size: 11)).foregroundStyle(Theme.secondaryText).padding(.trailing, 10)
        }
    }

    private func profileRow(_ profile: ClaudeProfile?) -> some View {
        let slug = profile?.slug
        let isSelected = selected == slug
        let signedIn = account(slug)
        return Button { selected = slug; selectedFolder = nil; loginError = nil } label: {
            HStack(spacing: 12) {
                ProfileAvatar(slug: slug)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(slug ?? "default").font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(Theme.primaryText)
                        if slug == nil { Badge("~/.claude") }
                        if profile?.isFallback == true || (slug == nil && !profiles.contains(where: \.isFallback)) {
                            Badge("Used by default")
                        }
                        if let use = profile?.description, !use.isEmpty {
                            Text(use).font(.system(size: 11)).foregroundStyle(Theme.secondaryText)
                                .lineLimit(1).truncationMode(.tail)
                                .help(use)
                        }
                    }
                    if let signedIn {
                        Text(signedIn.organization.map { "\(signedIn.email) · \($0)" } ?? signedIn.email)
                            .font(.system(size: 11)).foregroundStyle(Theme.secondaryText)
                            .lineLimit(1).truncationMode(.middle)
                    } else {
                        Label("Not signed in", systemImage: "exclamationmark.circle")
                            .font(.system(size: 11)).foregroundStyle(.orange)
                    }
                }
                Spacer(minLength: 8)
                folderAccessTag(profile)
            }
            .padding(.horizontal, 12).padding(.vertical, 9)
            .background(isSelected ? Theme.rowSelection : Color.clear)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("profiles-row-\(slug ?? "default")")
    }

    @ViewBuilder private func folderAccessTag(_ profile: ClaudeProfile?) -> some View {
        if let profile, profile.restrictsFolders {
            let n = profile.allowedFolders.count
            Label(n == 0 ? "No folders" : n == 1 ? "1 folder" : "\(n) folders",
                  systemImage: n == 0 ? "lock.slash" : "lock.fill")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(n == 0 ? Color.orange : Theme.secondaryText)
                .help(n == 0 ? "Restricted with no folders: no tab can open under it"
                             : "Opens only in its listed folders")
        } else {
            Text("Any folder").font(.system(size: 11)).foregroundStyle(Theme.secondaryText)
        }
    }

    // MARK: - Detail

    @ViewBuilder private var detail: some View {
        let slug = current?.slug
        SettingsCard(slug ?? "default",
                     slug == nil ? "Today's Claude login in `~/.claude`. Tabs use it unless you choose another profile."
                                 : "Tabs under this profile bill the account below.") {
            VStack(alignment: .leading, spacing: 0) {
                DetailRow("Account") { accountValue(slug) }
                Divider()
                DetailRow("Use for") {
                    if current != nil {
                        VStack(alignment: .leading, spacing: 5) {
                            TextField("e.g. Example Corp repos — the company Team plan",
                                      text: descriptionBinding, axis: .vertical)
                                .textFieldStyle(.roundedBorder)
                                .font(.system(size: 12))
                                .lineLimit(1...3)
                                .focused($editingDescription)
                                .accessibilityIdentifier("profile-description")
                            Text("Saved as you type. Agents read this in the bridge's profile list to suggest "
                                 + "the right profile; they only use a profile when you ask.")
                                .font(.system(size: 11)).foregroundStyle(Theme.secondaryText)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    } else {
                        Text("Everything not covered by another profile")
                            .font(.system(size: 12)).foregroundStyle(Theme.primaryText)
                        Spacer()
                    }
                }
                if let profile = current {
                    Divider()
                    DetailRow("Color") { colorPicker(profile) }
                }
                Divider()
                DetailRow("By default") {
                    if let profile = current {
                        VStack(alignment: .leading, spacing: 5) {
                            Toggle("Use when no profile is chosen", isOn: Binding(
                                get: { profile.isFallback },
                                set: { model.setFallbackClaudeProfile($0 ? profile.slug : nil); reload() }))
                                .toggleStyle(.checkbox)
                                .font(.system(size: 12))
                                .accessibilityIdentifier("profile-fallback")
                            Text(profile.restrictsFolders
                                 ? "New tabs, schedules and the bridge's commission tool use \(profile.slug) when "
                                     + "nothing says otherwise — in its folders only; elsewhere they use ~/.claude."
                                 : "New tabs, schedules and the bridge's commission tool use \(profile.slug) when "
                                     + "nothing says otherwise.")
                                .font(.system(size: 11)).foregroundStyle(Theme.secondaryText)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    } else {
                        let fallback = profiles.first(where: \.isFallback)
                        Text(fallback.map { "Used where \($0.slug) doesn't apply" } ?? "Used when no profile is chosen")
                            .font(.system(size: 12)).foregroundStyle(Theme.primaryText)
                        Spacer()
                    }
                }
                Divider()
                DetailRow("Config folder") {
                    HStack(spacing: 8) {
                        Text(configPath(slug)).font(.system(size: 12, design: .monospaced))
                            .foregroundStyle(Theme.primaryText).textSelection(.enabled)
                        Spacer()
                        Button("Show in Finder") {
                            NSWorkspace.shared.activateFileViewerSelecting(
                                [model.sessions.claudeHome(profile: slug)])
                        }
                        .controlSize(.small)
                    }
                }
                Divider()
                if let profile = current {
                    DetailRow("Folder access") {
                        Picker("Folder access", selection: Binding(
                            get: { profile.restrictsFolders },
                            set: { var p = profile; p.restrictsFolders = $0; save(p) })) {
                            Text("Any folder").tag(false)
                            Text("Only these folders").tag(true)
                        }
                        .pickerStyle(.segmented).labelsHidden().fixedSize()
                        .accessibilityIdentifier("profile-restrict")
                        Spacer()
                    }
                    if profile.restrictsFolders { folderTable(profile).padding(.bottom, 12) }
                    Divider()
                    HStack {
                        Spacer()
                        Button("Remove Profile\u{2026}", role: .destructive) { confirmingRemove = profile }
                            .foregroundStyle(.red)
                            .accessibilityIdentifier("profile-remove")
                    }
                    .padding(.top, 12)
                } else {
                    DetailRow("Folder access") {
                        Text("Any folder").font(.system(size: 12)).foregroundStyle(Theme.primaryText)
                        Text("— the default profile is never restricted")
                            .font(.system(size: 12)).foregroundStyle(Theme.secondaryText)
                        Spacer()
                    }
                }
            }
        }
    }

    @ViewBuilder private func accountValue(_ slug: String?) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                if let signedIn = account(slug) {
                    Image(systemName: "checkmark.seal.fill").foregroundStyle(Theme.checkGreen)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(signedIn.email).font(.system(size: 12)).foregroundStyle(Theme.primaryText)
                        if let org = signedIn.organization {
                            Text(org).font(.system(size: 11)).foregroundStyle(Theme.secondaryText)
                        }
                    }
                } else {
                    Image(systemName: "exclamationmark.circle.fill").foregroundStyle(.orange)
                    Text("Not signed in").font(.system(size: 12)).foregroundStyle(Theme.primaryText)
                }
                Spacer()
                if let slug {
                    Button(account(slug) == nil ? "Log In\u{2026}" : "Log In Again\u{2026}") {
                        if let error = model.loginClaudeProfile(slug) {
                            loginError = error
                        } else {
                            model.showSettings = false
                        }
                    }
                    .controlSize(.small)
                    .help("Open a tab under \(slug); claude asks you to log in there")
                    .accessibilityIdentifier("profile-login")
                }
            }
            if let loginError, slug != nil {
                Label(loginError, systemImage: "xmark.circle.fill")
                    .font(.system(size: 11)).foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func folderTable(_ profile: ClaudeProfile) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            BorderedList {
                if profile.allowedFolders.isEmpty {
                    VStack(spacing: 4) {
                        Image(systemName: "folder.badge.plus").font(.system(size: 20, weight: .light))
                            .foregroundStyle(Theme.secondaryText)
                        Text("No folders yet").font(.system(size: 12, weight: .medium))
                            .foregroundStyle(Theme.primaryText)
                        Text("Until you add one, no tab can open under \(profile.slug).")
                            .font(.system(size: 11)).foregroundStyle(Theme.secondaryText)
                    }
                    .frame(maxWidth: .infinity).padding(.vertical, 16)
                }
                ForEach(Array(profile.allowedFolders.enumerated()), id: \.element) { index, folder in
                    if index > 0 { Divider().padding(.leading, 34) }
                    folderRow(folder)
                }
            } footer: {
                ListFooterButton(symbol: "plus", help: "Add folders", id: "profile-add-folder") { pickingFolder = true }
                ListFooterButton(symbol: "minus", help: "Remove the selected folder", id: "profile-remove-folder",
                                 disabled: selectedFolder == nil) {
                    var p = profile
                    p.allowedFolders.removeAll { $0 == selectedFolder }
                    selectedFolder = nil
                    save(p)
                }
                Spacer()
            }
            Text("Subfolders are included. A tab under \(profile.slug) anywhere else is refused — from the "
                 + "New Session form, a schedule, the bridge's commission tool, restore, reload or fork.")
                .font(.system(size: 11)).foregroundStyle(Theme.secondaryText)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.leading, 140)
    }

    private func folderRow(_ folder: String) -> some View {
        let exists = FileManager.default.fileExists(atPath: (folder as NSString).expandingTildeInPath)
        return Button { selectedFolder = folder } label: {
            HStack(spacing: 10) {
                Image(systemName: "folder.fill").foregroundStyle(accentStyle.color).frame(width: 14)
                Text((folder as NSString).abbreviatingWithTildeInPath)
                    .font(.system(size: 12, design: .monospaced)).foregroundStyle(Theme.primaryText)
                    .lineLimit(1).truncationMode(.middle)
                Spacer()
                if !exists {
                    Text("Missing").font(.system(size: 10, weight: .medium)).foregroundStyle(.orange)
                        .help("This folder does not exist on this Mac")
                }
            }
            .padding(.horizontal, 10).padding(.vertical, 7)
            .background(selectedFolder == folder ? Theme.rowSelection : Color.clear)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    // MARK: - Sharing

    private var sharingCard: some View {
        SettingsCard("What a new profile shares",
                     "Added profiles link back to `~/.claude`, so they work the way the default one does.") {
            HStack(alignment: .top, spacing: 24) {
                sharingColumn("Shared with ~/.claude", symbol: "link", items: [
                    ("Settings, hooks and keybindings", "settings.json · hooks · keybindings.json"),
                    ("Instructions", "CLAUDE.md"),
                    ("Skills, commands and agents", "skills · commands · agents · output-styles"),
                    ("Plugins", "plugins"),
                    ("Memory and transcripts", "projects"),
                    ("MCP servers", "copied once from ~/.claude.json"),
                ])
                sharingColumn("Separate for each profile", symbol: "person.crop.circle", items: [
                    ("Login", "in the Keychain, per config folder"),
                    ("Account and folder trust", ".claude.json"),
                    ("Running sessions", "sessions/"),
                ])
            }
        }
    }

    private func sharingColumn(_ title: String, symbol: String, items: [(String, String)]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title.uppercased()).font(.system(size: 10, weight: .semibold)).tracking(0.5)
                .foregroundStyle(Theme.secondaryText)
            ForEach(items, id: \.0) { item in
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: symbol).font(.system(size: 11)).foregroundStyle(Theme.secondaryText)
                        .frame(width: 14).padding(.top, 1)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(item.0).font(.system(size: 12)).foregroundStyle(Theme.primaryText)
                        Text(item.1).font(.system(size: 10.5, design: .monospaced))
                            .foregroundStyle(Theme.secondaryText)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

// MARK: - New profile

/// "New Profile": a name, checked as it is typed, and what creating it will do.
struct NewProfileSheet: View {
    let existing: Set<String>
    /// Creates the profile (name, description); returns why not, or nil when it was created.
    let create: (String, String) -> String?
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var useFor = ""
    @State private var error: String?
    @FocusState private var focused: Bool

    private var slug: String { name.trimmingCharacters(in: .whitespaces) }
    private var problem: String? {
        guard !slug.isEmpty else { return nil }
        if slug == "default" { return "\u{201C}default\u{201D} is the profile you already have." }
        if existing.contains(slug) { return "A profile named \(slug) already exists." }
        if !ClaudeProfiles.isValidSlug(slug) { return "Use lowercase letters, digits and single hyphens." }
        return nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 12) {
                ProfileAvatar(slug: slug.isEmpty ? "?" : slug, size: 40)
                VStack(alignment: .leading, spacing: 2) {
                    Text("New Profile").font(.system(size: 15, weight: .semibold))
                    Text("A separate Claude login that tabs can run under.")
                        .font(.system(size: 12)).foregroundStyle(Theme.secondaryText)
                }
            }
            VStack(alignment: .leading, spacing: 6) {
                Text("Name").font(.system(size: 11, weight: .medium)).foregroundStyle(Theme.secondaryText)
                TextField("team", text: $name)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 13, design: .monospaced))
                    .focused($focused)
                    .onSubmit(submit)
                    .accessibilityIdentifier("profile-new-name")
                if let message = problem ?? error {
                    Label(message, systemImage: "xmark.circle.fill").font(.system(size: 11)).foregroundStyle(.red)
                } else {
                    Text(slug.isEmpty ? "Lowercase letters, digits and hyphens — e.g. team, personal."
                                      : "Creates ~/.claude-\(slug)")
                        .font(.system(size: 11, design: slug.isEmpty ? .default : .monospaced))
                        .foregroundStyle(Theme.secondaryText)
                }
            }
            VStack(alignment: .leading, spacing: 6) {
                Text("Use for").font(.system(size: 11, weight: .medium)).foregroundStyle(Theme.secondaryText)
                TextField("e.g. Example Corp repos — the company Team plan", text: $useFor, axis: .vertical)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 13))
                    .lineLimit(1...3)
                    .accessibilityIdentifier("profile-new-description")
                Text("Agents read this to suggest the right profile; they only use one when you ask.")
                    .font(.system(size: 11)).foregroundStyle(Theme.secondaryText)
            }
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: "info.circle").foregroundStyle(Theme.secondaryText)
                Text("Admiral opens a tab under the new profile. Log in there with the account it should "
                     + "bill; claude remembers it for every later tab on this profile.")
                    .font(.system(size: 11)).foregroundStyle(Theme.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(10)
            .background(RoundedRectangle(cornerRadius: 7).fill(Theme.chipBackground))
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Create & Log In", action: submit)
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
                    .disabled(slug.isEmpty || problem != nil)
                    .accessibilityIdentifier("profile-create")
            }
        }
        .padding(20)
        .frame(width: 420)
        .background(Theme.contentBackground)
        .onAppear { focused = true }
    }

    private func submit() {
        guard !slug.isEmpty, problem == nil else { return }
        if let failure = create(slug, useFor) {
            error = failure
            return
        }
        dismiss()
    }
}

// MARK: - Building blocks

/// A profile's mark: its initial on a color derived from its name (the default: the accent).
struct ProfileAvatar: View {
    @EnvironmentObject private var model: AppModel
    let slug: String?
    var size: CGFloat = 30

    /// The color picked in Settings for this profile, else one derived from its name.
    private var colorHex: String? {
        slug.flatMap { s in model.claudeProfiles.first { $0.slug == s }?.colorHex }
    }

    var body: some View {
        Circle().fill(ProfileColor.color(slug: slug, hex: colorHex).gradient)
            .frame(width: size, height: size)
            .overlay(Text(String((slug ?? "d").prefix(1)).uppercased())
                .font(.system(size: size * 0.45, weight: .semibold)).foregroundStyle(.white))
    }
}

/// A small capsule label ("Default").
private struct Badge: View {
    let text: String
    init(_ text: String) { self.text = text }
    var body: some View {
        Text(text).font(.system(size: 9.5, weight: .semibold))
            .padding(.horizontal, 6).padding(.vertical, 2)
            .background(Capsule().fill(Theme.chipBackground))
            .overlay(Capsule().stroke(Theme.bubbleBorder))
            .foregroundStyle(Theme.secondaryText)
    }
}

/// System Settings' inset list: rows on the content fill inside a hairline border, with a
/// footer bar for `+`/`−`. Shared by Settings → Profiles and Settings → Workspaces.
struct BorderedList<Rows: View, Footer: View>: View {
    @ViewBuilder let rows: Rows
    @ViewBuilder let footer: Footer

    var body: some View {
        VStack(spacing: 0) {
            VStack(spacing: 0) { rows }
            Divider()
            HStack(spacing: 0) { footer }.frame(height: 26).background(Theme.chipBackground.opacity(0.5))
        }
        .background(Theme.contentBackground)
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).stroke(Theme.bubbleBorder))
    }
}

struct ListFooterButton: View {
    let symbol: String
    let help: String
    let id: String
    var disabled = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: 11, weight: .medium))
                .frame(width: 26, height: 26).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(disabled ? Theme.secondaryText.opacity(0.4) : Theme.primaryText)
        .disabled(disabled)
        .help(help)
        .accessibilityIdentifier(id)
        .overlay(alignment: .trailing) { Rectangle().fill(Theme.bubbleBorder).frame(width: 1, height: 14) }
    }
}

/// A labelled detail row: the label in a fixed column, the value beside it.
private struct DetailRow<Value: View>: View {
    let label: String
    @ViewBuilder let value: Value

    init(_ label: String, @ViewBuilder value: () -> Value) {
        self.label = label
        self.value = value()
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(label).font(.system(size: 12)).foregroundStyle(Theme.secondaryText)
                .frame(width: 128, alignment: .leading)
            HStack(spacing: 8) { value }
        }
        .padding(.vertical, 10)
    }
}
