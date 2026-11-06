import SwiftUI
import AppKit
import AdmiralCore

/// The accent in effect (Settings → Appearance), as SwiftUI colours that resolve per theme.
///
/// It reaches views through the environment (`accentStyle`), not a static: a static colour leaves
/// every view that observes no model (the send button, a question's options) on the old accent
/// after a change, while an environment value redraws each view that reads it. Equal styles draw
/// the same, so a change of choice, or of macOS's own accent for `.system`, redraws.
struct AccentStyle: Equatable {
    let choice: AccentChoice
    /// Bumped when macOS's accent changes (`AppModel.systemAccentRevision`).
    var systemRevision = 0

    var color: Color { color(.accent) }
    var onColor: Color { color(.onAccent) }
    var chipBackground: Color { color(.chipBackground) }
    var chipText: Color { color(.chipText) }
    var promptBackground: Color { color(.promptBackground) }

    /// The tokens for one theme: the palette's colour, or macOS's accent read in that appearance.
    static func tokens(_ choice: AccentChoice, in appearance: NSAppearance) -> AccentTokens {
        let dark = appearance.isDarkAqua
        let base = choice.swatch.map { dark ? $0.dark : $0.light } ?? systemAccent(in: appearance)
        return AccentTokens.make(base, for: dark ? .dark : .light)
    }

    private static func systemAccent(in appearance: NSAppearance) -> SRGB {
        let c = Theme.resolved(.controlAccentColor, in: appearance)
        return SRGB(red: Double(c.redComponent), green: Double(c.greenComponent), blue: Double(c.blueComponent))
    }

    private func color(_ token: AccentToken) -> Color {
        let choice = choice
        return Color(nsColor: NSColor(name: nil) { appearance in
            NSColor(srgb: Self.tokens(choice, in: appearance)[token])
        })
    }
}

extension EnvironmentValues {
    /// The accent every view draws with (`View.admiralAccent`). Defaults to violet, as Admiral shipped.
    @Entry var accentStyle = AccentStyle(choice: .violet)
}

extension View {
    /// Hands `style` down: to views that read `accentStyle`, and as the tint SwiftUI's own
    /// controls (toggles, prominent buttons, segmented pickers) use. Applied at every window root.
    func admiralAccent(_ style: AccentStyle) -> some View {
        environment(\.accentStyle, style).tint(style.color)
    }
}

/// A prominent button filled with the accent and labelled in its on-colour. SwiftUI's own
/// `.borderedProminent` draws a white label whatever the tint, which is under 3:1 on the darker accents.
struct AccentProminentButtonStyle: ButtonStyle {
    @Environment(\.accentStyle) private var accent
    @Environment(\.isEnabled) private var enabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(accent.onColor)
            .padding(.horizontal, 10)
            .padding(.vertical, 3)
            .background(RoundedRectangle(cornerRadius: 6).fill(accent.color))
            .overlay {
                if configuration.isPressed { RoundedRectangle(cornerRadius: 6).fill(.black.opacity(0.18)) }
            }
            .opacity(enabled ? 1 : 0.4)
    }
}

extension ButtonStyle where Self == AccentProminentButtonStyle {
    static var accentProminent: AccentProminentButtonStyle { AccentProminentButtonStyle() }
}
