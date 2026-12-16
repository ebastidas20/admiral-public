import SwiftUI
import AdmiralCore

/// Settings → Notifications. The master switch and the per-kind toggles are all enforced in
/// one place, `NotificationService.post(kind:…)` (via `NotificationPolicy`), so nothing that
/// posts can bypass them.
struct NotificationsSettingsView: View {
    @EnvironmentObject private var model: AppModel
    @AppStorage(NotificationPolicy.questionKey) private var question = true
    @AppStorage(NotificationPolicy.needsInputKey) private var needsInput = true
    @AppStorage(NotificationPolicy.terminalKey) private var terminal = true
    @AppStorage(NotificationPolicy.doneKey) private var done = true
    @AppStorage(NotificationPolicy.nudgeKey) private var nudge = false
    @State private var asking = true
    @State private var askingText = AttentionInstructions.builtIn
    /// False until `onAppear` has loaded the stored values, so loading never writes them back.
    @State private var askingLoaded = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                SettingsCard("Notifications",
                             "How Admiral tells you a tab needs you. Banners are macOS "
                                + "notifications (they need Admiral's notification permission in "
                                + "System Settings); clicking one focuses that tab. Badge is the "
                                + "amber \"!\" on the tab and, on the Dock icon, the number of tabs "
                                + "that need you; it clears when you select the tab or type in it. "
                                + "Off posts nothing. Existing tabs pick up hook changes when "
                                + "restarted.") {
                    Picker("Notify with", selection: $model.notifyChoice) {
                        ForEach(AppModel.NotifyChoice.allCases) { Text($0.label).tag($0) }
                    }
                    .pickerStyle(.radioGroup)
                    .accessibilityIdentifier("settings-notifications-style")
                }
                SettingsCard("What to notify about",
                             "A question always notifies. Permission/input and terminal "
                                + "notifications are skipped while Admiral is frontmost and that "
                                + "tab is selected. All are off when Notify with is Off.") {
                    VStack(alignment: .leading, spacing: 8) {
                        Toggle("Claude asks a question (AskUserQuestion)", isOn: $question)
                            .accessibilityIdentifier("settings-notify-question")
                        Toggle("Needs permission / input", isOn: $needsInput)
                            .accessibilityIdentifier("settings-notify-needs-input")
                        Toggle("Terminal notifications (OSC)", isOn: $terminal)
                            .accessibilityIdentifier("settings-notify-terminal")
                        Toggle("Tab finished (watchdog done / all goals met)", isOn: $done)
                            .accessibilityIdentifier("settings-notify-done")
                        Toggle("Nudges (Watchdog/Goals) — off by default", isOn: $nudge)
                            .accessibilityIdentifier("settings-notify-nudge")
                    }
                    .toggleStyle(.switch)
                    .disabled(!model.notificationsEnabled)
                }
                askingCard
            }
            .padding(20)
        }
        .onAppear {
            askingLoaded = false   // every appearance reloads without writing back
            let base = model.sessions.supportDir
            asking = AttentionInstructions.isEnabled(base: base)
            askingText = AttentionInstructions.text(base: base)
            Task { @MainActor in askingLoaded = true }
        }
        .onChange(of: asking) { _, on in
            guard askingLoaded else { return }
            AttentionInstructions.setEnabled(on, base: model.sessions.supportDir)
        }
        .onChange(of: askingText) { _, text in
            guard askingLoaded else { return }
            // Saving the built-in verbatim stores nothing, so a better default later still
            // reaches whoever never changed it.
            let isBuiltIn = text.trimmingCharacters(in: .whitespacesAndNewlines) == AttentionInstructions.builtIn
            AttentionInstructions.set(isBuiltIn ? nil : text, base: model.sessions.supportDir)
        }
    }

    private var askingIsDefault: Bool {
        let trimmed = askingText.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty || trimmed == AttentionInstructions.builtIn
    }

    /// What every session is told about asking for the user, in the MCP `instructions` it reads
    /// when it connects.
    private var askingCard: some View {
        SettingsCard("Asking for you",
                     "What sessions are told about reaching you: when they need your input, they "
                        + "call `notify` on their own. The default also asks them not to mention "
                        + "the notification in their reply. Your text replaces all of it; Restore "
                        + "default brings the default back. Turn it off and they stop calling "
                        + "`notify` on their own (a question still raises the \"!\" badge). Applies "
                        + "to sessions started after a change (or a reloaded tab).") {
            VStack(alignment: .leading, spacing: 10) {
                Toggle("Ask sessions to notify you when they need your input", isOn: $asking)
                    .toggleStyle(.switch)
                    .accessibilityIdentifier("settings-attention-toggle")
                FieldEditor(text: $askingText,
                            placeholder: "Empty: sessions get the built-in text.",
                            monospaced: true, height: 120, identifier: "settings-attention-text")
                    .disabled(!asking)
                    .opacity(asking ? 1 : 0.5)
                if !model.notificationsEnabled {
                    Text("Notifications are off above, so a session's notify posts nothing.")
                        .font(.system(size: 11))
                        .foregroundStyle(Theme.secondaryText)
                }
                HStack {
                    Text(!asking ? "Off — sessions aren't asked to notify you."
                         : askingIsDefault ? "Using the built-in text." : "Using your text.")
                        .font(.system(size: 11))
                        .foregroundStyle(Theme.secondaryText)
                    Spacer()
                    Button("Restore default") { askingText = AttentionInstructions.builtIn }
                        .font(.system(size: 11))
                        .disabled(!asking || askingIsDefault)
                        .accessibilityIdentifier("settings-attention-restore")
                }
            }
        }
    }
}
