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
            }
            .padding(20)
        }
    }
}
