import SwiftUI
import AdmiralCore

/// The context ring: a track and an arc filled to used/size (`fill`), or — the window size unknown
/// (a Claude tab) — the same circle dashed with no fill: same measure, size unknown. Near
/// compact it is amber and heavier, so the warning is never colour alone.
struct ContextRing: View {
    /// 0…1; nil = the window size is unknown.
    let fill: Double?
    var near = false
    /// The ring's colour when not near compact (`Theme.staleText` for a stale reading).
    var tint: Color = Theme.secondaryText
    var diameter: CGFloat = 10

    var body: some View {
        let width: CGFloat = near ? 2.5 : 1.5
        ZStack {
            if let fill {
                Circle().stroke(tint.opacity(0.45), lineWidth: width)
                Circle().trim(from: 0, to: min(max(fill, 0), 1))
                    .stroke(near ? Theme.busyAmber : tint, style: StrokeStyle(lineWidth: width, lineCap: .round))
                    .rotationEffect(.degrees(-90))
            } else {
                Circle().stroke(tint, style: StrokeStyle(lineWidth: width, dash: [2.2, 1.8]))
            }
        }
        .frame(width: diameter, height: diameter)
        .padding(1)
    }
}

extension ContextUsage {
    /// The ring's fill, used/size; nil when the size is unknown.
    var ringFill: Double? { size > 0 ? Double(used) / Double(size) : nil }
}

/// The sidebar's "about to compact" mark: the chip's ring, small and amber at the tab's fill, so
/// one meaning has one shape. Its tooltip is the context hover the chip shows too.
struct CompactGlyph: View {
    /// A tab whose `warns` is true: the caller shows the mark only then.
    let display: ContextUsage.Display

    var body: some View {
        ContextRing(fill: display.context.ringFill, near: true, diameter: 8)
            .help(display.hover)
            .accessibilityElement()
            .accessibilityLabel("Context nearly full, will compact soon")
            .accessibilityIdentifier("session-compact-glyph")
    }
}

/// The quiet line under a turn's reply (ACP or Claude): the totals, opening on one row per model.
struct TurnTokensFooter: View {
    let tokens: TurnTokens
    /// The Chat view's record of open (`ChatRowChoices`), under this key; else the view's own.
    let choiceKey: String?
    private let initiallyOpen: Bool
    @State private var localOpen: Bool
    @Environment(\.chatRowChoices) private var choices

    private var open: Bool {
        // In a Chat view: the setting (`initiallyOpen`) until the reader opens or closes this one.
        get { choiceKey.flatMap { choices?.isOn($0, otherwise: initiallyOpen) } ?? localOpen }
        nonmutating set {
            if let choiceKey, let choices { choices.set(choiceKey, newValue) } else { localOpen = newValue }
        }
    }

    /// The chevron's column: the summary starts at the same x whether it is open or not, and the
    /// model rows start where the summary does.
    private static let chevronWidth: CGFloat = 10
    private static let gap: CGFloat = 4
    static let help = "Tokens processed across this turn\u{2019}s requests \u{2014} "
        + "not the conversation\u{2019}s context."

    init(tokens: TurnTokens, expanded: Bool, choiceKey: String? = nil) {
        self.tokens = tokens
        self.choiceKey = choiceKey
        initiallyOpen = expanded
        _localOpen = State(initialValue: expanded)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            if tokens.byModel.count < 2 {
                Text(tokens.summary).help(Self.help)
            } else {
                Button { open.toggle() } label: {
                    HStack(spacing: Self.gap) {
                        Image(systemName: open ? "chevron.down" : "chevron.right")
                            .font(.system(size: 8, weight: .semibold))
                            .frame(width: Self.chevronWidth)
                        Text(tokens.summary)
                    }
                }
                .buttonStyle(.plain)
                .help(Self.help)
                .accessibilityValue(open ? "expanded" : "collapsed")
            }
            if open, tokens.byModel.count > 1 {
                Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 2) {
                    ForEach(Array(tokens.byModel.enumerated()), id: \.offset) { _, row in
                        GridRow {
                            Text(ContextUsage.modelLabel(row.model) ?? row.model)
                            Text(row.summary)
                        }
                        .help(row.model)
                    }
                }
                .padding(.leading, Self.chevronWidth + Self.gap)
            }
        }
        .font(.system(size: 11).monospacedDigit())
        .foregroundStyle(Theme.secondaryText)
        .accessibilityIdentifier("chat-turn-tokens")
    }
}
