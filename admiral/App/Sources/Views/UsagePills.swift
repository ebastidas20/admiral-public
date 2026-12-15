import SwiftUI
import AdmiralCore

/// The status bar's weekly usage, on any login with usage data: the pace (five chevrons, 1–5 lit) and,
/// beside it, the percent used, both for the tab's own Claude profile. `StatusBarTrailing`
/// redraws them against the clock every 30 s, so the projection moves between the 5-minute polls,
/// and picks how much of them fits (`StatusBarFit.steps`).
struct UsagePills: View {
    let usage: ProfileUsage
    /// The profile's name for the tooltip: its slug, or "default" for the `~/.claude` login.
    let profile: String
    let now: Date
    /// How much of them the bar has room for: the pace as chevrons only (`paceCompact`, its
    /// words in the tooltip), and whether the percent pill is drawn (else its figure is in the
    /// pace's tooltip).
    var step = StatusBarFit.Step(prFolded: false, paceCompact: false, showsPercent: true)

    var body: some View {
        let display = usage.display(now: now)
        HStack(spacing: StatusBarFit.spacing) {
            PacePill(pace: display.pace, compact: step.paceCompact,
                     help: usage.paceHelp(profile: profile, now: now, formatDate: Self.resetText))
            if step.showsPercent {
                PercentPill(pace: display.pace,
                            help: usage.percentHelp(profile: profile, now: now, formatDate: Self.resetText))
            }
        }
        .fixedSize()
    }

    /// "Wed, Dec 9 at 3:00 PM" in the user's locale and time zone.
    static func resetText(_ date: Date) -> String {
        date.formatted(.dateTime.weekday(.abbreviated).month(.abbreviated).day().hour().minute())
    }
}

extension View {
    /// The status bar's house chip: 11 pt secondary text on a square chip background, 9/5 padding.
    /// Every chip in the bar (`StatusBar.chip`, the usage pills) is drawn with it.
    func statusChip() -> some View {
        foregroundStyle(Theme.secondaryText)
            .padding(.horizontal, 9)
            .padding(.vertical, 5)
            .background(Rectangle().fill(Theme.chipBackground))
    }
}

/// Five chevrons, the first `level` lit in the level's color, then the level's words. Nil pace
/// (unknown): nothing lit, "Usage unavailable".
struct PacePill: View {
    let pace: UsagePace?
    /// Chevrons only, for a narrow status bar (the words are in the tooltip).
    var compact = false
    let help: String

    static let unavailable = "Usage unavailable"

    static func color(_ level: PaceLevel) -> Color {
        switch level {
        case .slow: return Color(red: 0.45, green: 0.62, blue: 0.95)
        case .paced: return Color(red: 0.35, green: 0.75, blue: 0.55)
        case .ideal: return Color(red: 0.20, green: 0.78, blue: 0.35)
        case .fast: return Color(red: 1.0, green: 0.62, blue: 0.0)
        case .tooFast: return Color(red: 0.95, green: 0.30, blue: 0.27)
        }
    }

    var body: some View {
        let lit = pace?.level.rawValue ?? 0
        let tint = pace.map { Self.color($0.level) } ?? Theme.secondaryText
        let label = pace?.label ?? Self.unavailable
        HStack(spacing: compact ? 0 : 5) {
            HStack(spacing: -3) {
                ForEach(1...5, id: \.self) { i in
                    let on = i <= lit
                    Image(systemName: "chevron.right")
                        .font(.system(size: 10, weight: .heavy))
                        .foregroundStyle(on ? tint : Color.secondary.opacity(0.3))
                        // The probe counts the chevrons drawn lit, not the level it was given.
                        .onAppear { recorder?.chevrons[i] = on }
                }
            }
            if compact {
                // Holds the line height of the words, so the pill stays as tall as its neighbours.
                Text(" ").font(.system(size: 11)).frame(width: 0).hidden()
            } else {
                Text(label).font(.system(size: 11)).lineLimit(1)
            }
        }
        .statusChip()
        .help(help)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Weekly usage pace")
        .accessibilityValue("\(lit) of 5 · \(label)")
        .accessibilityIdentifier("status-usage-pace")
        .onAppear {
            recorder?.pace = "\(lit) of 5 · \(label)"
            recorder?.paceCompact = compact
            recorder?.paceHelp = help
        }
    }

    @Environment(\.statusBarRecorder) private var recorder
}

/// The weekly percent used, one decimal; "—" when unknown.
struct PercentPill: View {
    let pace: UsagePace?
    let help: String

    var body: some View {
        let text = pace.map { UsagePace.percentLabel($0.used) } ?? "\u{2014}"
        HStack(spacing: 5) {
            Image(systemName: "gauge.open.with.lines.needle.33percent").font(.system(size: 10))
            Text(text).font(.system(size: 11)).monospacedDigit().lineLimit(1)
        }
        .statusChip()
        .help(help)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Weekly limit used")
        .accessibilityValue(text)
        .accessibilityIdentifier("status-usage-percent")
        .onAppear {
            recorder?.percent = text
            recorder?.percentHelp = help
        }
    }

    @Environment(\.statusBarRecorder) private var recorder
}

/// Set by `-probeProfilesUI` only: the status bar writes what it drew into it. Offscreen, a
/// pill (no control of its own) is not in the accessibility tree the probes read, and `.help`
/// cannot be rendered, so this is how the probe knows what the real bar drew, or left out.
final class StatusBarRecorder {
    /// The pace pill's "<lit> of 5 · <label>"; nil = not drawn.
    var pace: String?
    /// Each chevron (1…5) as drawn: lit or not.
    var chevrons: [Int: Bool] = [:]
    var percent: String?
    /// Whether the pace pill was drawn without its words (a narrow bar).
    var paceCompact: Bool?
    var paceHelp: String?
    var percentHelp: String?
    /// The right end's step the bar settled on (`StatusBarFit.steps`); nil = no right end.
    var step: StatusBarFit.Step?
    /// One left chip's widths: the one it was given, its icon-alone (least), floor, comfortable
    /// and whole widths (`StatusBarFit.Chip`).
    struct Chip {
        var given, least, floor, comfort, ideal: CGFloat
    }
    /// Each left chip by its role ("branch", "checklist", …).
    var chips: [String: Chip] = [:]
    /// The merge confirm's title once it has opened (`PRChipsView.mergePopover`); nil = never.
    var mergeConfirm: String?
    /// The width the bar's row needs, and the width it was given: needed > given = overflow.
    var needed: CGFloat?
    var given: CGFloat?
    /// The row's height (the bar less its padding): one line is a chip's height.
    var rowHeight: CGFloat?
    /// Where the right end starts (its leading edge, at the row's middle), in the bar's
    /// window coordinates as SwiftUI placed it: the probe clicks the PR chip there.
    var trailingOrigin: CGPoint?

    var litChevrons: Int { chevrons.values.filter { $0 }.count }
}

private struct StatusBarRecorderKey: EnvironmentKey {
    static let defaultValue: StatusBarRecorder? = nil
}

extension EnvironmentValues {
    var statusBarRecorder: StatusBarRecorder? {
        get { self[StatusBarRecorderKey.self] }
        set { self[StatusBarRecorderKey.self] = newValue }
    }
}
