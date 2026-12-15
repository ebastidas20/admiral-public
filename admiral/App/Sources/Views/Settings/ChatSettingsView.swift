import SwiftUI
import AdmiralCore

/// Settings → Chat. "Show tool calls in the conversation" decides where tool calls and hook
/// notices are drawn (`ChatRows`); the Activity panel lists them either way.
struct ChatSettingsView: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                SettingsCard("Conversation",
                             "Off: each run of tool calls and hook notices between messages becomes one "
                                + "\u{201C}3 tool calls\u{201D} row you can open. The Activity panel "
                                + "(\(Shortcuts.toggleActivity)) lists every call either way.") {
                    Toggle("Show tool calls in the conversation", isOn: $model.showToolCallsInChat)
                        .accessibilityIdentifier("settings-chat-show-tools")
                }
                SettingsCard("Layout",
                             "Off: the conversation and the composer sit in a centered 760 pt column. "
                                + "On: they span the whole pane. Group chats keep the column.") {
                    Toggle("Use the full window width", isOn: $model.chatFullWidth)
                        .accessibilityIdentifier("settings-chat-full-width")
                }
                SettingsCard("Usage",
                             "Context is how much of the conversation\u{2019}s window is in use, in tokens. "
                                + "The weekly limit is separate: it shows as the pills at the status "
                                + "bar\u{2019}s right end. Claude tabs show their tokens but not the window "
                                + "size.") {
                    VStack(alignment: .leading, spacing: 8) {
                        Toggle("Show context in the status bar", isOn: $model.showContextReadout)
                            .accessibilityIdentifier("settings-chat-context-readout")
                        Toggle("Mark tabs close to auto-compact", isOn: $model.showCompactWarning)
                            .accessibilityIdentifier("settings-chat-compact-warning")
                        VStack(alignment: .leading, spacing: 2) {
                            Stepper("Warn when \(model.compactWarnPercent)% of the window is left",
                                    value: $model.compactWarnPercent, in: 1...50)
                                .disabled(!model.showCompactWarning)
                                .accessibilityIdentifier("settings-chat-compact-percent")
                            Text("Applies to agent tabs, whose window size is known. Claude tabs never warn.")
                                .font(.system(size: 11))
                                .foregroundStyle(Theme.secondaryText)
                                .accessibilityIdentifier("settings-chat-compact-caption")
                        }
                        Picker("Tokens per turn", selection: $model.turnTokensMode) {
                            Text("Off").tag(ChatUsageSettings.TurnTokensMode.off)
                            Text("Collapsed").tag(ChatUsageSettings.TurnTokensMode.collapsed)
                            Text("Expanded by model").tag(ChatUsageSettings.TurnTokensMode.expanded)
                        }
                        .accessibilityIdentifier("settings-chat-turn-tokens")
                    }
                    .toggleStyle(.switch)
                }
            }
            .padding(20)
        }
    }
}
