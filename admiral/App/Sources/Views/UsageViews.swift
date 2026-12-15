import SwiftUI
import AdmiralCore

/// The composer's context readout, "ctx 230k/1M · Opus": tokens, never a bar or a percent.
struct ContextReadout: View {
    let context: ContextUsage

    var body: some View {
        Text(context.readout)
            .font(.system(size: 11).monospacedDigit())
            .foregroundStyle(Theme.secondaryText)
            .lineLimit(1)
            .help(context.detail)
            .accessibilityLabel(context.accessibilityValue)
            .accessibilityIdentifier("chat-context-readout")
    }
}

/// The sidebar's "about to compact" mark: a half-filled circle (`circle.lefthalf.filled`),
/// distinct from the unread and working dots.
struct CompactGlyph: View {
    let context: ContextUsage

    var body: some View {
        Image(systemName: "circle.lefthalf.filled")
            .font(.system(size: 9))
            .foregroundStyle(Theme.busyAmber)
            .help(context.detail)
            .accessibilityLabel("Context nearly full, will compact soon")
            .accessibilityIdentifier("session-compact-glyph")
    }
}

/// The quiet line under an ACP turn's reply: the totals, opening on one row per model.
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
