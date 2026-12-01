import SwiftUI
import AdmiralCore

/// Above the composer: the tab's subagents and background commands, one row each, like Claude
/// Code's background rows — what it is, how long it has run, and its tokens once its source
/// reports them (`BackgroundWork.status`). A row opens its activity; a running ACP row can be
/// hidden (`BackgroundWork.canDismiss`).
struct BackgroundStrip: View {
    let session: AgentSession

    var body: some View {
        // Elapsed time ticks here, not on the session, and the clock runs only while a row needs it.
        if BackgroundWork.needsClock(session.backgroundWork, dismissed: session.backgroundDismissed, now: .now) {
            TimelineView(.periodic(from: .now, by: 1)) { strip(now: $0.date) }
        }
    }

    @ViewBuilder private func strip(now: Date) -> some View {
        let rows = BackgroundWork.visible(
            session.backgroundWork, dismissed: session.backgroundDismissed, now: now)
        if !rows.isEmpty {
            VStack(alignment: .leading, spacing: 4) {
                ForEach(rows) { BackgroundRow(session: session, item: $0, now: now) }
            }
            .chatColumnWidth(alignment: .leading)
            .frame(maxWidth: .infinity)
            .padding(.horizontal, 28)
            .padding(.bottom, 6)
            .accessibilityIdentifier("background-strip")
        }
    }
}

private struct BackgroundRow: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.accentStyle) private var accentStyle
    let session: AgentSession
    let item: BackgroundItem
    let now: Date
    @State private var open = false

    var body: some View {
        HStack(spacing: 8) {
            Button { open.toggle() } label: {
                HStack(spacing: 8) {
                    Image(systemName: Self.symbol(item.kind))
                        .font(.system(size: 11)).foregroundStyle(accentStyle.color).frame(width: 14)
                    if item.endedAt == nil { PulseDot() }
                    Text(item.title)
                        .font(.system(size: 12, weight: .medium)).foregroundStyle(Theme.primaryText)
                        .lineLimit(1).truncationMode(.tail)
                    if item.kind == .subagent, let type = item.detail {
                        Text(type).font(.system(size: 11)).foregroundStyle(Theme.secondaryText).lineLimit(1)
                    }
                    Spacer(minLength: 8)
                    Text(BackgroundWork.status(item, now: now))
                        .font(.system(size: 11).monospacedDigit()).foregroundStyle(Theme.secondaryText).lineLimit(1)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(item.detail ?? item.title)
            .accessibilityIdentifier("background-row-\(item.id)")
            .popover(isPresented: $open, arrowEdge: .top) { BackgroundActivityView(session: session, item: item) }
            if BackgroundWork.canDismiss(item) {
                Button { model.sessions.dismissBackgroundItem(session.id, id: item.id) } label: {
                    Image(systemName: "xmark").font(.system(size: 9, weight: .semibold))
                }
                .buttonStyle(.borderless)
                .foregroundStyle(Theme.secondaryText)
                .help(item.endReported
                      ? "Hide this row. Its end is up to the agent to report."
                      : "Hide this row. The agent does not report when background work ends.")
                .accessibilityIdentifier("background-dismiss-\(item.id)")
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(accentStyle.color.opacity(0.10)))
    }

    static func symbol(_ kind: BackgroundItem.Kind) -> String {
        switch kind {
        case .subagent: "person.2"
        case .command: "terminal"
        case .monitor: "dot.radiowaves.left.and.right"
        }
    }
}

/// A row's popover: what it is, then its activity, read when it opens (`SessionManager.backgroundActivity`).
struct BackgroundActivityView: View {
    @EnvironmentObject var model: AppModel
    let session: AgentSession
    let item: BackgroundItem
    @State private var activity: BackgroundActivity?

    var body: some View {
        BackgroundActivityList(item: item, activity: activity)
            .task(id: item) { activity = await model.sessions.backgroundActivity(session.id, item: item) }
    }
}

/// The popover's content for what was read; nil = still reading. Split out so a probe draws it.
struct BackgroundActivityList: View {
    let item: BackgroundItem
    let activity: BackgroundActivity?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(item.title).font(.system(size: 13, weight: .semibold)).lineLimit(2)
            if let detail = item.detail {
                Text(detail)
                    .font(.system(size: 11, design: item.kind == .subagent ? .default : .monospaced))
                    .foregroundStyle(Theme.secondaryText).lineLimit(3).textSelection(.enabled)
            }
            Divider()
            switch activity {
            case nil:
                ProgressView().controlSize(.small)
            case let .calls(entries)?:
                if entries.isEmpty {
                    Text("No tool calls yet.").font(.system(size: 11)).foregroundStyle(Theme.secondaryText)
                } else {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 5) { ForEach(entries) { row($0) } }
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(maxHeight: 260)
                }
            case let .output(text)?:
                ScrollView {
                    Text(text.isEmpty ? "(no output yet)" : text)
                        .font(.system(size: 11, design: .monospaced)).textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: 260)
            case let .unavailable(why)?:
                Label(why, systemImage: "info.circle").font(.system(size: 11)).foregroundStyle(Theme.secondaryText)
            }
        }
        .padding(12)
        .frame(width: 420, alignment: .leading)
        .accessibilityIdentifier("background-activity")
    }

    @ViewBuilder private func row(_ entry: ActivityEntry) -> some View {
        HStack(spacing: 6) {
            switch entry.kind {
            case let .tool(tool):
                Image(systemName: tool.status == .running ? "circle.dotted"
                      : tool.status == .failed ? "xmark.circle" : "checkmark.circle")
                    .font(.system(size: 10))
                    .foregroundStyle(tool.status == .failed ? Theme.failureRed : Theme.secondaryText)
                Text(tool.name).font(.system(size: 11, weight: .medium))
                Text(tool.title).font(.system(size: 11)).foregroundStyle(Theme.secondaryText)
                    .lineLimit(1).truncationMode(.middle)
            case let .hook(text):
                Image(systemName: "bell").font(.system(size: 10)).foregroundStyle(Theme.secondaryText)
                Text(text).font(.system(size: 11)).lineLimit(1)
            }
            Spacer(minLength: 0)
        }
    }
}
