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
            }
            .padding(20)
        }
    }
}
