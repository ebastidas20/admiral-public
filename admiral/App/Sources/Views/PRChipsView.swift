import SwiftUI
import AdmiralCore

/// The PR status chips (open · merge/blocked · approvals · checks), shared by the status bar
/// and the touched-repos panel. The caller supplies a `confirmingMerge` binding (the model's
/// on the status bar, so ⇧⌘M can drive it; a local @State in panel rows) and the merge action.
struct PRChipsView: View {
    @Environment(\.accentStyle) private var accentStyle
    let pr: PRStatus
    @Binding var confirmingMerge: Bool
    var onMerge: () -> Void = {}
    /// The status bar short of room: only the `PR #n` chip, its status in the tooltip. It still
    /// holds the merge confirm, so ⇧⌘M works at any width.
    var folded = false
    @FocusState private var confirmFocused: Bool
    @Environment(\.openURL) private var openURL

    private let green = Theme.checkGreen
    private let red = Color(nsColor: .systemRed)

    var body: some View {
        if folded {
            openButton
                .help("Open PR #\(pr.number) in browser \u{2014} \(statusSummary)")
                .popover(isPresented: canConfirm ? $confirmingMerge : .constant(false), arrowEdge: .top) { mergePopover }
        } else {
            chips
        }
    }

    /// Whether the merge confirm can open: an open PR that is ready to merge.
    private var canConfirm: Bool { !pr.isMerged && pr.canMerge }

    private var openButton: some View {
        Button { if let url = URL(string: pr.url) { openURL(url) } } label: {
            coloredChip("link", "PR #\(pr.number)", accentStyle.color)
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("pr-open")
    }

    /// "ready to merge, 1 approval, checks 12✓ 2•": the folded chip's tooltip.
    private var statusSummary: String {
        if pr.isMerged { return "merged" }
        let approvals = "\(pr.approvals) approval\(pr.approvals == 1 ? "" : "s")"
        let checks = pr.checksPassed + pr.checksRunning + pr.checksFailed > 0 ? ", checks \(checksText)" : ""
        return (pr.canMerge ? "ready to merge" : "blocked") + ", " + approvals + checks
    }

    private var chips: some View {
        FlowLayout(spacing: 8, lineSpacing: 8) {
            openButton
                .help("Open PR #\(pr.number) in browser")

            if pr.isMerged {
                coloredChip("checkmark.seal.fill", "Merged", accentStyle.color)
            } else {
                if canConfirm {
                    Button { confirmingMerge = true } label: {
                        coloredChip("arrow.triangle.merge", "Merge", green)
                    }
                    .buttonStyle(.plain)
                    .help("Merge PR #\(pr.number)")
                    .popover(isPresented: $confirmingMerge, arrowEdge: .top) { mergePopover }
                } else {
                    coloredChip("lock.fill", "Blocked", Theme.secondaryText)
                        .help("Blocked — needs required approvals/checks before it can merge")
                }
                coloredChip("checkmark.circle.fill", "\(pr.approvals)",
                            pr.approvals > 0 ? green : Theme.secondaryText)
                if pr.checksPassed + pr.checksRunning + pr.checksFailed > 0 {
                    coloredChip("checklist", checksText, checksColor)
                }
            }
        }
    }

    private var checksText: String {
        var parts: [String] = []
        if pr.checksPassed > 0 { parts.append("\(pr.checksPassed)✓") }
        if pr.checksRunning > 0 { parts.append("\(pr.checksRunning)•") }
        if pr.checksFailed > 0 { parts.append("\(pr.checksFailed)✗") }
        return parts.isEmpty ? "no checks" : parts.joined(separator: " ")
    }

    private var checksColor: Color {
        if pr.checksFailed > 0 { return red }
        if pr.checksRunning > 0 { return Theme.busyAmber }
        if pr.checksPassed > 0 { return green }
        return Theme.secondaryText
    }

    @ViewBuilder
    private var mergePopover: some View {
        VStack(alignment: .leading, spacing: 10) {
            // Verbatim: a localized interpolation groups the number ("#4,182").
            Text(verbatim: "Merge PR #\(pr.number)?").font(.system(size: 12, weight: .semibold))
            if !pr.title.isEmpty {
                Text(pr.title).font(.system(size: 11)).foregroundStyle(Theme.secondaryText).lineLimit(2)
            }
            HStack {
                Button("Open PR") {
                    if let url = URL(string: pr.url) { openURL(url) }
                    confirmingMerge = false
                }.buttonStyle(.link)
                Spacer()
                Button("Cancel") { confirmingMerge = false }
                    .keyboardShortcut(.cancelAction)
                    .focused($confirmFocused)
                Button("Merge") { confirmingMerge = false; onMerge() }
                    .keyboardShortcut(.defaultAction).buttonStyle(.borderedProminent).tint(green)
            }
        }
        .padding(14).frame(width: 290)
        .onAppear {
            confirmFocused = true
            recorder?.mergeConfirm = "Merge PR #\(pr.number)?"
        }
        .onExitCommand { confirmingMerge = false }
    }

    /// `-probeProfilesUI` only: told when the merge confirm opens.
    @Environment(\.statusBarRecorder) private var recorder

    private func coloredChip(_ icon: String, _ text: String, _ color: Color) -> some View {
        HStack(spacing: 5) {
            Image(systemName: icon).font(.system(size: 10))
            Text(text).font(.system(size: 11, weight: .medium))
        }
        .foregroundStyle(color)
        .padding(.horizontal, 9).padding(.vertical, 5)
        .background(Rectangle().fill(color.opacity(0.15)))
    }
}
