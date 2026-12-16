import SwiftUI
import AdmiralCore

/// What a sleeping tab shows in place of its terminal or chat: the faded avatar with its "zZ",
/// why it is asleep, and Awake, which resumes its claude at the same conversation.
struct AsleepPanel: View {
    @Environment(\.accentStyle) private var accentStyle
    let session: AgentSession
    let onAwake: () -> Void

    var body: some View {
        VStack(spacing: 14) {
            Avatar(session: session, size: 64)
            Text("\(session.displayTitle) is asleep")
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(Theme.primaryText)
            Text("This tab went to sleep after inactivity, to save memory.\n"
                 + "Its conversation is kept; Awake resumes it where it left off.")
                .font(.system(size: 12))
                .foregroundStyle(Theme.secondaryText)
                .multilineTextAlignment(.center)
            Button(action: onAwake) {
                Text("Awake").font(.system(size: 13, weight: .semibold)).padding(.horizontal, 10)
            }
            .buttonStyle(.borderedProminent)
            .tint(accentStyle.color)
            .controlSize(.large)
            .keyboardShortcut(.defaultAction)
            .accessibilityIdentifier("session-awake")
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .paneBackground(Theme.contentBackground)
        .accessibilityIdentifier("session-asleep-panel")
    }
}
