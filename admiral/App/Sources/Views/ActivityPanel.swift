import SwiftUI
import AdmiralCore

/// The selected tab's Activity: every tool call (status, duration, output on click) and every
/// hook notice, newest first — for ACP and PTY tabs alike (`ChatActivity`). Beside Footprint.
struct ActivityPanel: View {
    @EnvironmentObject var model: AppModel

    private var session: AgentSession? { model.sessions.selectedSession }
    private var entries: [ActivityEntry] { session.flatMap { model.sessions.activity[$0.id] } ?? [] }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("Activity").font(.system(size: 13, weight: .semibold)).foregroundStyle(Theme.primaryText)
                Spacer()
                Button { model.showActivityPanel = false } label: { Image(systemName: "xmark") }
                    .buttonStyle(.plain).help("Hide (\(Shortcuts.toggleActivity))")
                    .accessibilityLabel("Close Activity")
            }
            .padding(.horizontal, 12).padding(.vertical, 10)
            Divider().opacity(0.5)
            if entries.isEmpty {
                Text("No tool calls yet")
                    .font(.system(size: 12)).foregroundStyle(Theme.secondaryText)
                    .padding(12)
                Spacer(minLength: 0)
            } else {
                ScrollView {
                    TimelineView(.periodic(from: .now, by: 1)) { context in
                        LazyVStack(alignment: .leading, spacing: 6) {
                            ForEach(entries) { entry in row(entry, now: context.date) }
                        }
                        .padding(10)
                    }
                }
            }
        }
        .frame(width: 320)
        .paneBackground(Theme.contentBackground)
        .accessibilityIdentifier("activity-panel")
    }

    @ViewBuilder private func row(_ entry: ActivityEntry, now: Date) -> some View {
        switch entry.kind {
        case let .tool(tool):
            VStack(alignment: .leading, spacing: 4) {
                ToolCard(tool: tool, trailing: ChatActivity.duration(entry, now: now).map(ChatActivity.durationLabel))
                if tool.status == .running, let output = session?.acpLiveOutput[tool.id] {
                    let tail = ChatTool.tail(output, lines: 4)
                    if !tail.isEmpty { ToolLiveTail(text: tail) }
                }
            }
        case let .hook(text):
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Image(systemName: "bolt.horizontal").font(.system(size: 10)).foregroundStyle(Theme.secondaryText)
                Text(text).font(.system(size: 12)).foregroundStyle(Theme.secondaryText)
                    .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                Text(ChatTime.short(entry.ts)).font(.system(size: 10.5)).foregroundStyle(Theme.secondaryText)
                    .help(ChatTime.full(entry.ts))
            }
            .padding(.horizontal, 8).padding(.vertical, 5)
            .accessibilityIdentifier("activity-hook")
        }
    }
}
