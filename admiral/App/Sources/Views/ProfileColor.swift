import SwiftUI
import AdmiralCore

/// A Claude account profile's color: the one picked in Settings → Profiles, else one derived
/// from its name, from the same swatches the tab avatar editor offers. The default (`~/.claude`)
/// login takes the avatar default (the accent is per-window, `accentStyle`). One place, so the Settings avatar, the New form, the schedule editor
/// and the sidebar dot always agree.
enum ProfileColor {
    /// The tab avatar editor's swatches less gray, which reads as "disabled" on a dot.
    static let swatches: [String] = AvatarEditorPopover.swatches.filter { $0 != "#8E8E93" }

    static func color(slug: String?, hex: String?) -> Color {
        if let hex, let picked = Color(hexString: hex) { return picked }
        guard let slug else { return Theme.avatarDefault }
        let sum = slug.unicodeScalars.reduce(0) { $0 &+ Int($1.value) }
        return Color(hexString: swatches[sum % swatches.count]) ?? Theme.avatarDefault
    }

    static func color(of profile: ClaudeProfile) -> Color { color(slug: profile.slug, hex: profile.colorHex) }
}

/// A round "any color" swatch the size of its neighbours: a hue ring around the current color,
/// ringed when the current color is a custom one. Click opens the system color panel; each
/// change there is handed to `pick`. (The system ColorPicker draws as a wide capsule that
/// ignores its frame, so it can't sit in a row of round swatches.)
struct CustomColorSwatch: View {
    let current: Color
    let isCustom: Bool
    var diameter: CGFloat = 20
    let pick: (Color) -> Void
    @StateObject private var panel = ColorPanelTarget()

    var body: some View {
        Button {
            panel.open(with: current, pick: pick)
        } label: {
            Circle()
                .strokeBorder(AngularGradient(colors: [.red, .yellow, .green, .cyan, .blue, .purple, .red],
                                              center: .center), lineWidth: 3)
                .background(Circle().fill(isCustom ? current : Color.clear).padding(4))
                .frame(width: diameter, height: diameter)
                .overlay(Circle().strokeBorder(Theme.primaryText.opacity(isCustom ? 0.65 : 0), lineWidth: 2)
                    .padding(-3))
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
    }
}

/// Points the shared NSColorPanel at one picker while it is in use.
@MainActor
final class ColorPanelTarget: NSObject, ObservableObject {
    private var pick: ((Color) -> Void)?

    func open(with color: Color, pick: @escaping (Color) -> Void) {
        self.pick = pick
        let panel = NSColorPanel.shared
        panel.showsAlpha = false
        panel.setTarget(self)
        panel.setAction(#selector(changed(_:)))
        panel.color = NSColor(color)
        panel.orderFront(nil)
    }

    @objc private func changed(_ sender: NSColorPanel) {
        pick?(Color(nsColor: sender.color))
    }
}

/// The mark on a tab's avatar that says it runs under a non-default profile: the tile's
/// top-left corner is cut off along a diagonal, and the cut-off slice, 1 pt apart, is drawn in
/// the profile's color. The gap is transparent, so it reads on a selected row as on any other.
/// A tab on the default login keeps its whole tile.
struct ProfileCornerMark: ViewModifier {
    @EnvironmentObject private var model: AppModel
    let slug: String?
    let size: CGFloat
    var gap: CGFloat = 1

    func body(content: Content) -> some View {
        if let slug {
            let profile = model.claudeProfiles.first { $0.slug == slug }
            let leg = (size * 0.44).rounded()
            let tile = RoundedRectangle(cornerRadius: size * 0.28, style: .continuous)
            ZStack {
                // A perpendicular gap of `gap` moves the diagonal's intercepts by gap·√2.
                content.mask(CornerRemainder(leg: leg + gap * 2.squareRoot()))
                tile.fill(ProfileColor.color(slug: slug, hex: profile?.colorHex))
                    .frame(width: size, height: size)
                    .clipShape(CornerSlice(leg: leg))
            }
            .help("Runs under the \(slug) profile")
            .accessibilityIdentifier("session-profile-mark")
        } else {
            content
        }
    }
}

/// The triangle at the top-left corner with both legs `leg` long.
struct CornerSlice: Shape {
    let leg: CGFloat
    func path(in rect: CGRect) -> Path {
        Path { p in
            p.move(to: rect.origin)
            p.addLine(to: CGPoint(x: rect.minX + leg, y: rect.minY))
            p.addLine(to: CGPoint(x: rect.minX, y: rect.minY + leg))
            p.closeSubpath()
        }
    }
}

/// The rect less that triangle.
struct CornerRemainder: Shape {
    let leg: CGFloat
    func path(in rect: CGRect) -> Path {
        Path { p in
            p.move(to: CGPoint(x: rect.minX + leg, y: rect.minY))
            p.addLine(to: CGPoint(x: rect.maxX, y: rect.minY))
            p.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY))
            p.addLine(to: CGPoint(x: rect.minX, y: rect.maxY))
            p.addLine(to: CGPoint(x: rect.minX, y: rect.minY + leg))
            p.closeSubpath()
        }
    }
}

/// What a tab's avatar carries in its bottom-right corner.
enum TabBadge {
    /// The tab needs the user: an amber "!".
    case attention
    /// The tab went to sleep after inactivity: a blue "zZ".
    case asleep
    /// The user set the tab to never sleep: a coffee bean. The "!" outranks it.
    case neverSleeps

    /// `attentionShown: false` (Settings → Notifications without the badge) skips the "!".
    init?(session: AgentSession, attentionShown: Bool = NotificationStyle.badgeShown()) {
        if session.asleep { self = .asleep }
        else if session.flagged && attentionShown { self = .attention }
        else if session.neverSleeps { self = .neverSleeps }
        else { return nil }
    }

    var label: String {
        switch self {
        case .attention: "Needs you"
        case .asleep: "Asleep"
        case .neverSleeps: "Never sleeps"
        }
    }

    var accessibilityID: String {
        switch self {
        case .attention: "session-attention-badge"
        case .asleep: "session-asleep-badge"
        case .neverSleeps: "session-never-sleeps-badge"
        }
    }
}

/// The S-shaped seam down a coffee bean's long axis, drawn in the bean's own frame.
struct CoffeeBeanCrease: Shape {
    func path(in r: CGRect) -> Path {
        var p = Path()
        p.move(to: CGPoint(x: r.midX, y: r.minY + r.height * 0.1))
        p.addCurve(to: CGPoint(x: r.midX, y: r.maxY - r.height * 0.1),
                   control1: CGPoint(x: r.minX + r.width * 0.15, y: r.minY + r.height * 0.4),
                   control2: CGPoint(x: r.maxX - r.width * 0.15, y: r.minY + r.height * 0.6))
        return p
    }
}

/// A `TabBadge` over the tile's bottom-right corner. The tile is cut away in a ring around it
/// instead of the badge carrying a ring of the background color, so it reads on any row —
/// selected, hovered, sidebar or sheet.
struct AttentionBadge: ViewModifier {
    let size: CGFloat
    var kind: TabBadge = .attention
    static let amber = Color(red: 1.0, green: 0.62, blue: 0.0)
    static let sleepBlue = Color(red: 0.45, green: 0.55, blue: 0.95)
    static let coffeeBrown = Color(red: 0.55, green: 0.36, blue: 0.22)

    @ViewBuilder
    private func face(_ d: CGFloat) -> some View {
        switch kind {
        case .attention:
            ZStack {
                Circle().fill(Self.amber)
                Text("!").font(.system(size: d * 0.72, weight: .heavy))
                    .foregroundStyle(.black.opacity(0.85))
            }
        case .asleep:
            ZStack {
                Circle().fill(Self.sleepBlue)
                HStack(alignment: .bottom, spacing: -d * 0.04) {
                    Text("z").font(.system(size: d * 0.42, weight: .heavy, design: .rounded)).offset(y: d * 0.06)
                    Text("Z").font(.system(size: d * 0.56, weight: .heavy, design: .rounded)).offset(y: -d * 0.06)
                }
                .foregroundStyle(.white)
            }
        case .neverSleeps:
            ZStack {
                Circle().fill(Self.coffeeBrown)
                // SF Symbols has no bean, and the cup's handle and saucer blur at badge size.
                ZStack {
                    Ellipse().fill(.white)
                    CoffeeBeanCrease().stroke(Self.coffeeBrown,
                                              style: StrokeStyle(lineWidth: max(1, d * 0.09), lineCap: .round))
                }
                .frame(width: d * 0.52, height: d * 0.74)
                .rotationEffect(.degrees(35))
            }
        }
    }

    private var label: String { kind.label }

    func body(content: Content) -> some View {
        let d = (size * 0.5).rounded()
        let gap = max(1.5, size * 0.06)
        // The badge's center, pushed past the corner so it overhangs.
        let center = CGPoint(x: size - d / 2 + size * 0.16 - gap, y: size - d / 2 + size * 0.14 - gap)
        content
            .mask {
                Rectangle()
                    .overlay {
                        Circle().frame(width: d + 2 * gap, height: d + 2 * gap)
                            .position(center)
                            .blendMode(.destinationOut)
                    }
                    .compositingGroup()
            }
            .overlay(alignment: .topLeading) {
                face(d)
                .frame(width: d, height: d)
                .position(center)
                .help(label)
                .accessibilityElement()
                .accessibilityLabel(label)
                .accessibilityIdentifier(kind.accessibilityID)
            }
    }
}

extension View {
    /// Badges a tab's avatar tile of side `size` with `badge` (nothing for nil).
    @ViewBuilder
    func tabBadge(_ badge: TabBadge?, size: CGFloat) -> some View {
        if let badge { modifier(AttentionBadge(size: size, kind: badge)) } else { self }
    }

    /// Cuts the profile's corner into a tab's avatar tile of side `size` (nothing for nil).
    func profileCornerMark(_ slug: String?, size: CGFloat) -> some View {
        modifier(ProfileCornerMark(slug: slug, size: size))
    }
}
