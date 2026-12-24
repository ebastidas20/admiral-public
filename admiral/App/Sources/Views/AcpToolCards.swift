import SwiftUI
import AdmiralCore

/// One tool call in an ACP tab's Chat: a compact row (what kind of call, what it did, how it
/// ended) that opens on a click to show what it produced — a command's output, or an edit's diff.
/// Collapsed by default; a call with nothing to show doesn't open.
struct ToolCard: View {
    let tool: ChatTool
    /// A label before the status mark — the Activity panel's duration. Chat leaves it off.
    var trailing: String? = nil

    @State private var localExpanded = false
    @Environment(\.toolCardsStartExpanded) private var startExpanded
    @Environment(\.chatRowChoices) private var choices

    /// Open or not: the Chat view's record of it (`ChatRowChoices`), so the card comes back open
    /// after a spell drawn as a spacer; elsewhere (the Activity panel) the card's own.
    private var expanded: Bool {
        get { choices?.isOn("tool:\(tool.id)", otherwise: false) ?? localExpanded }
        nonmutating set {
            if let choices { choices.set("tool:\(tool.id)", newValue) } else { localExpanded = newValue }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            if expanded, hasDetail {
                Rectangle().fill(Theme.bubbleBorder).frame(height: 1)
                detail
            }
        }
        .background(RoundedRectangle(cornerRadius: 8).fill(Theme.planCardBackground))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(Theme.bubbleBorder))
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .padding(.leading, 34)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("acp-tool-\(tool.status.rawValue)")
        .onAppear { if startExpanded { expanded = true } }
    }

    private var hasDetail: Bool {
        switch tool.detail {
        case .none: false
        case let .output(text): !text.isEmpty
        case .diff: true
        }
    }

    private var header: some View {
        // Never `.disabled`: a disabled plain button dims its label, and a call with nothing to
        // show should look like any other. The action just does nothing.
        Button {
            guard hasDetail else { return }
            withAnimation(.easeOut(duration: 0.12)) { expanded.toggle() }
        } label: {
            HStack(spacing: 8) {
                Image(systemName: Self.symbol(for: tool.name))
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(Theme.secondaryText)
                    .frame(width: 16)
                Text(tool.title)
                    .font(.system(size: 12, design: .monospaced))
                    .foregroundStyle(Theme.primaryText)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(tool.title)
                Spacer(minLength: 6)
                if let trailing {
                    Text(trailing).font(.system(size: 11).monospacedDigit()).foregroundStyle(Theme.secondaryText)
                }
                if hasDetail {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(Theme.secondaryText)
                        .rotationEffect(.degrees(expanded ? 90 : 0))
                }
                ToolStatusMark(status: tool.status)
            }
            .padding(.horizontal, 10).padding(.vertical, 6)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityRemoveTraits(hasDetail ? [] : .isButton)
        .accessibilityLabel("\(tool.name): \(tool.title)")
        .accessibilityValue(tool.status.rawValue)
    }

    @ViewBuilder private var detail: some View {
        switch tool.detail {
        case .none: EmptyView()
        case let .output(text): ToolOutputView(text: text, heightKey: "output:\(tool.id)")
        case let .diff(path, hunks, created):
            ToolDiffView(path: path, hunks: hunks, created: created, choiceKey: "diff:\(tool.id)")
        }
    }

    /// The kind icon, by the Claude tool name.
    static func symbol(for name: String) -> String {
        switch name {
        case "Bash": "terminal"
        case "Edit", "Write": "pencil"
        case "Read": "doc.text"
        case "Grep": "magnifyingglass"
        case "WebFetch": "globe"
        default: "wrench.and.screwdriver"
        }
    }
}

extension EnvironmentValues {
    /// Probe only: every tool card opens already expanded (`-probeAgentsUI` draws the details).
    @Entry var toolCardsStartExpanded = false
    /// Probe only: every folded run of activity in Chat opens already expanded.
    @Entry var chatActivityRunsStartExpanded = false
    /// Probe only: a reply's hover controls (Copy, Expand) show without a pointer over it.
    @Entry var chatControlsRevealed = false
    /// Settings → Appearance "Chat width", set once at the Chat view root. Default off, so
    /// anything outside a Chat tab (the group window) keeps the 760 pt column.
    @Entry var chatFullWidth = false
}

/// Running, done or failed: a spinner, a green check, a red cross.
private struct ToolStatusMark: View {
    let status: ChatTool.Status

    var body: some View {
        Group {
            switch status {
            case .running:
                ProgressView().controlSize(.mini)
            case .completed:
                Image(systemName: "checkmark").font(.system(size: 10, weight: .bold))
                    .foregroundStyle(Theme.checkGreen)
            case .failed:
                Image(systemName: "xmark").font(.system(size: 10, weight: .bold))
                    .foregroundStyle(Theme.failureRed)
            }
        }
        .frame(width: 14, height: 14)
    }
}

/// What a call printed, mono, in a box that grows to 12 lines and scrolls past that. Only the
/// end of a long output is drawn (`ChatTool.shown`); the copy button copies all of it.
private struct ToolOutputView: View {
    let text: String
    private let shown: ChatTool.Shown

    @State private var copied = false
    @State private var hovering = false
    @State private var contentHeight: CGFloat = 0
    /// Where the Chat view keeps the measured height (`ChatRowChoices.heights`): drawn again after
    /// a spell as a spacer, the output opens at its height at once — measuring from zero made it
    /// short for a frame, then full, and each change moved the reader's offset.
    let heightKey: String?
    @Environment(\.chatRowChoices) private var choices

    /// 12 lines of 11.5pt mono, plus the text's vertical padding.
    private static let maxHeight: CGFloat = 12 * 14 + 16

    init(text: String, heightKey: String? = nil) {
        self.text = text
        self.shown = ChatTool.shown(text)
        self.heightKey = heightKey
    }

    /// The measured height, or the one kept from before while this view has not measured yet.
    private var height: CGFloat {
        contentHeight > 0 ? contentHeight : heightKey.flatMap { choices?.heights[$0] } ?? 0
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if shown.truncated {
                Text("Showing the last \(shown.lines) lines")
                    .font(.system(size: 11))
                    .foregroundStyle(Theme.secondaryText)
                    .padding(.horizontal, 10).padding(.top, 6)
            }
            // Height from the measured content, so wrapped long lines count too.
            ScrollView(.vertical) {
                content.onGeometryChange(for: CGFloat.self) { $0.size.height } action: { measured in
                    contentHeight = measured
                    if let heightKey { choices?.heights[heightKey] = measured }
                }
            }
            .frame(height: min(height, Self.maxHeight))
        }
        .overlay(alignment: .topTrailing) {
            CopyControl(label: "Copy output", copied: $copied) { ChatClipboard.copy(text) }
                .opacity(hovering || copied ? 1 : 0)
                .padding(4)
        }
        .onHover { hovering = $0 }
    }

    private var content: some View {
        Text(shown.text)
            .font(.system(size: 11.5, design: .monospaced))
            .foregroundStyle(Theme.primaryText)
            .textSelection(.enabled)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 10).padding(.vertical, 8)
    }
}

/// An edit's diff: the path (with a badge for a new file), then each hunk's lines with both
/// texts' line numbers in the gutter. Long diffs stop at 40 lines until "Show all".
private struct ToolDiffView: View {
    @Environment(\.accentStyle) private var accentStyle
    let path: String
    let created: Bool
    private let rows: [LineDiff.NumberedLine]
    private let gutter: CGFloat

    /// The Chat view's record of "Show all" (`ChatRowChoices`), under this key; else the view's own.
    let choiceKey: String?
    @State private var localShowAll = false
    @Environment(\.chatRowChoices) private var choices

    private var showAll: Bool {
        get { choiceKey.flatMap { choices?.isOn($0, otherwise: false) } ?? localShowAll }
        nonmutating set {
            if let choiceKey, let choices { choices.set(choiceKey, newValue) } else { localShowAll = newValue }
        }
    }

    private static let collapsedLines = 40
    /// "Show all" still stops here: every row is its own view in an eager stack.
    private static let maxLines = 500

    init(path: String, hunks: [LineDiff.Hunk], created: Bool, choiceKey: String? = nil) {
        self.path = path
        self.created = created
        self.choiceKey = choiceKey
        let rows = LineDiff.numbered(hunks)
        self.rows = rows
        self.gutter = Self.gutterWidth(rows)
    }

    var body: some View {
        let capped = LineDiff.capped(rows, limit: showAll ? Self.maxLines : Self.collapsedLines)
        let visible = Array(capped.rows)
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Text(path)
                    .font(.system(size: 11.5, design: .monospaced))
                    .foregroundStyle(Theme.secondaryText)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(path)
                if created {
                    Text("New file")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(Theme.primaryText)
                        .padding(.horizontal, 6).padding(.vertical, 2)
                        .background(RoundedRectangle(cornerRadius: 4).fill(Theme.diffAdded))
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 10).padding(.vertical, 6)

            ForEach(Array(visible.enumerated()), id: \.offset) { index, row in
                if index > 0, row.hunk != visible[index - 1].hunk { hunkGap(gutter) }
                DiffRow(row: row, gutter: gutter)
            }

            if capped.hidden > 0 {
                if showAll {
                    Text("\(capped.hidden) more lines not shown")
                        .font(.system(size: 11.5))
                        .foregroundStyle(Theme.secondaryText)
                        .padding(.horizontal, 10).padding(.vertical, 6)
                } else {
                    Button("Show all \(rows.count) lines") { showAll = true }
                        .buttonStyle(.plain)
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(accentStyle.color)
                        .padding(.horizontal, 10).padding(.vertical, 6)
                }
            }
        }
        .padding(.bottom, 4)
    }

    /// Wide enough for the biggest number either side shows.
    private static func gutterWidth(_ rows: [LineDiff.NumberedLine]) -> CGFloat {
        let biggest = rows.reduce(1) { max($0, $1.old ?? 0, $1.new ?? 0) }
        return CGFloat(String(biggest).count) * 7 + 10
    }

    private func hunkGap(_ gutter: CGFloat) -> some View {
        Text("⋯")
            .font(.system(size: 11, design: .monospaced))
            .foregroundStyle(Theme.secondaryText)
            .padding(.leading, gutter * 2 + 4)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, 1)
    }
}

private struct DiffRow: View {
    let row: LineDiff.NumberedLine
    let gutter: CGFloat

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 0) {
            number(row.old)
            number(row.new)
            Text(marker)
                .frame(width: 14)
                .foregroundStyle(Theme.secondaryText)
            Text(row.line.text)
                .foregroundStyle(row.line.kind == .context ? Theme.secondaryText : Theme.primaryText)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .font(.system(size: 11.5, design: .monospaced))
        .padding(.trailing, 10)
        .padding(.vertical, 0.5)
        .background(fill)
    }

    private func number(_ value: Int?) -> some View {
        Text(value.map(String.init) ?? "")
            .font(.system(size: 10.5, design: .monospaced))
            .foregroundStyle(Theme.secondaryText.opacity(0.7))
            .frame(width: gutter, alignment: .trailing)
    }

    private var marker: String {
        switch row.line.kind {
        case .context: " "
        case .added: "+"
        case .removed: "-"
        }
    }

    private var fill: Color {
        switch row.line.kind {
        case .context: .clear
        case .added: Theme.diffAdded
        case .removed: Theme.diffRemoved
        }
    }
}

/// Under the Working row: the last lines a running command has printed, as it streams.
struct ToolLiveTail: View {
    let text: String

    var body: some View {
        Text(text)
            .font(.system(size: 11, design: .monospaced))
            .foregroundStyle(Theme.secondaryText)
            .lineLimit(6)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 10).padding(.vertical, 6)
            .background(RoundedRectangle(cornerRadius: 6).fill(Theme.planCardBackground))
            .padding(.leading, 34)
            .accessibilityIdentifier("chat-working-output")
    }
}
