import SwiftUI
import AdmiralCore

/// Settings → Appearance. Binds the same `themeMode` the titlebar moon button and the
/// ⌘/ palette cycle, so all three stay in sync and the change applies immediately.
struct AppearanceSettingsView: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                SettingsCard("Theme",
                             "Auto follows macOS. Applies immediately — the titlebar moon "
                                + "button and the ⌘/ palette cycle this same setting.") {
                    Picker("", selection: $model.themeMode) {
                        Text("Auto").tag(ThemeMode.auto)
                        Text("Light").tag(ThemeMode.light)
                        Text("Dark").tag(ThemeMode.dark)
                    }
                    .pickerStyle(.segmented).labelsHidden()
                    .frame(maxWidth: 320)
                    .accessibilityIdentifier("settings-theme-picker")
                }
                SettingsCard("Sidebar position",
                             "Right puts the sidebar on the right; Footprint and Activity then open on the left.") {
                    Picker("", selection: $model.sidebarPosition) {
                        Text("Left").tag(SidebarPosition.left)
                        Text("Right").tag(SidebarPosition.right)
                    }
                    .pickerStyle(.segmented).labelsHidden()
                    .frame(maxWidth: 200)
                    .accessibilityIdentifier("settings-sidebar-position")
                }
                SettingsCard("Chat width",
                             "Off: the conversation and the composer sit in a centered 760 pt column. "
                                + "On: they span the whole pane. Group chats keep the column.") {
                    Toggle("Use the full window width", isOn: $model.chatFullWidth)
                        .accessibilityIdentifier("settings-chat-full-width")
                }
                SettingsCard("Accent color",
                             "Links, the send button, selected options and highlights. A colour is made "
                                + "darker or lighter where needed so text in it stays readable.") {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack(spacing: 8) {
                            ForEach(AccentChoice.allCases) { choice in
                                AccentSwatch(choice: choice, selected: model.accentChoice == choice) {
                                    model.accentChoice = choice
                                }
                            }
                        }
                        Text(model.accentChoice.title)
                            .font(.system(size: 12)).foregroundStyle(Theme.secondaryText)
                    }
                }
            }
            .padding(20)
        }
    }
}

/// One accent in the picker: its colour in the current theme (macOS's for System, marked with a
/// window glyph), ringed when chosen.
private struct AccentSwatch: View {
    @EnvironmentObject private var model: AppModel
    let choice: AccentChoice
    let selected: Bool
    let pick: () -> Void

    var body: some View {
        let style = AccentStyle(choice: choice, systemRevision: model.systemAccentRevision)
        Button(action: pick) {
            Circle().fill(style.color)
                .frame(width: 22, height: 22)
                .overlay {
                    if choice == .system {
                        Image(systemName: "macwindow").font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(style.onColor)
                    }
                }
                .padding(3)
                .overlay(Circle().stroke(selected ? Theme.primaryText : Color.clear, lineWidth: 2))
        }
        .buttonStyle(.plain)
        .help(choice.title)
        .accessibilityLabel(choice.title)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier("settings-accent-\(choice.rawValue)")
    }
}
