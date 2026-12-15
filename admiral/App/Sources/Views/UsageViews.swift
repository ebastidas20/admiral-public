import SwiftUI
import AdmiralCore

/// The status bar's context chip for one tab, decided by `AppModel.contextChip(for:)`.
struct ContextChipState: Equatable {
    let context: ContextUsage
    /// Close to auto-compact (Settings → Chat's percent): ring and text amber.
    let near: Bool
    /// `ContextUsage.hoverText`: the tooltip and the accessibility label.
    let hover: String
}

/// The context chip's icon: a ring filled to used/size when the window size is known (an ACP
/// tab), else a neutral "amount" glyph (a Claude tab: its size is unknown, so no progress).
struct ContextChipIcon: View {
    let context: ContextUsage
    let near: Bool

    var body: some View {
        if context.size > 0 {
            let fill = min(max(Double(context.used) / Double(context.size), 0), 1)
            ZStack {
                Circle().stroke(Theme.secondaryText.opacity(0.3), lineWidth: 2)
                Circle().trim(from: 0, to: fill)
                    .stroke(near ? Theme.busyAmber : Theme.secondaryText,
                            style: StrokeStyle(lineWidth: 2, lineCap: .round))
                    .rotationEffect(.degrees(-90))
            }
            .frame(width: 10, height: 10)
            .padding(1)
        } else {
            Image(systemName: "text.alignleft").font(.system(size: 10))
        }
    }
}

/// The sidebar's "about to compact" mark: a half-filled circle (`circle.lefthalf.filled`),
/// distinct from the unread and working dots. `hover` is the context hover the chip shows too.
struct CompactGlyph: View {
    let hover: String

    var body: some View {
        Image(systemName: "circle.lefthalf.filled")
            .font(.system(size: 9))
            .foregroundStyle(Theme.busyAmber)
            .help(hover)
            .accessibilityLabel("Context nearly full, will compact soon")
            .accessibilityIdentifier("session-compact-glyph")
    }
}

/// The quiet line under a turn's reply (ACP or Claude): the totals, opening on one row per model.
struct TurnTokensFooter: View {
    let tokens: TurnTokens
    @State private var open: Bool

    init(tokens: TurnTokens, expanded: Bool) {
        self.tokens = tokens
        _open = State(initialValue: expanded)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            if tokens.byModel.count < 2 {
                Text(tokens.summary)
            } else {
                Button { open.toggle() } label: {
                    HStack(spacing: 4) {
                        Image(systemName: open ? "chevron.down" : "chevron.right")
                            .font(.system(size: 8, weight: .semibold))
                        Text(tokens.summary)
                    }
                }
                .buttonStyle(.plain)
                .accessibilityValue(open ? "expanded" : "collapsed")
            }
            if open, tokens.byModel.count > 1 {
                ForEach(tokens.byModel, id: \.model) { row in
                    Text("\(row.model)   \(row.summary)").padding(.leading, 12)
                }
            }
        }
        .font(.system(size: 11).monospacedDigit())
        .foregroundStyle(Theme.secondaryText)
        .accessibilityIdentifier("chat-turn-tokens")
    }
}
