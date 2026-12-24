import Foundation

/// An sRGB colour, components 0…1: what the accent palette and its contrast checks work in.
public struct SRGB: Hashable, Sendable {
    public var red: Double
    public var green: Double
    public var blue: Double

    public init(red: Double, green: Double, blue: Double) {
        self.red = min(max(red, 0), 1)
        self.green = min(max(green, 0), 1)
        self.blue = min(max(blue, 0), 1)
    }

    public init(hex: UInt32) {
        self.init(red: Double((hex >> 16) & 0xFF) / 255, green: Double((hex >> 8) & 0xFF) / 255,
                  blue: Double(hex & 0xFF) / 255)
    }

    public static let white = SRGB(hex: 0xFFFFFF)
    public static let black = SRGB(hex: 0x000000)

    /// `0xRRGGBB`.
    public var hex: UInt32 {
        func byte(_ c: Double) -> UInt32 { UInt32((c * 255).rounded()) }
        return byte(red) << 16 | byte(green) << 8 | byte(blue)
    }

    /// One channel in linear light, the space relative luminance is defined in.
    public static func linear(_ c: Double) -> Double {
        c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4)
    }

    /// WCAG relative luminance.
    public var luminance: Double {
        0.2126 * Self.linear(red) + 0.7152 * Self.linear(green) + 0.0722 * Self.linear(blue)
    }

    /// WCAG contrast ratio, 1…21.
    public func contrast(with other: SRGB) -> Double {
        let a = luminance, b = other.luminance
        return (max(a, b) + 0.05) / (min(a, b) + 0.05)
    }

    /// `amount` of the way from this colour to `other` (0 = this, 1 = `other`), per channel.
    public func mixed(with other: SRGB, amount: Double) -> SRGB {
        SRGB(red: red + (other.red - red) * amount, green: green + (other.green - green) * amount,
             blue: blue + (other.blue - blue) * amount)
    }
}

/// Settings → Appearance accent: one of a fixed palette of eight (violet by default) or macOS's own.
public enum AccentChoice: String, CaseIterable, Identifiable, Sendable {
    case system, violet, blue, teal, green, orange, red, pink, graphite

    public static let key = "admiral.appearance.accent"
    public var id: String { rawValue }

    /// A stored value wins; missing or unknown is `.violet`, the look Admiral shipped with.
    public static func stored(in defaults: UserDefaults) -> AccentChoice {
        defaults.string(forKey: key).flatMap(AccentChoice.init(rawValue:)) ?? .violet
    }

    /// The fixed palette, in picker order.
    public static var palette: [AccentChoice] { allCases.filter { $0 != .system } }

    public var title: String {
        switch self {
        case .system: "System"
        case .violet: "Violet"
        case .blue: "Blue"
        case .teal: "Teal"
        case .green: "Green"
        case .orange: "Orange"
        case .red: "Red"
        case .pink: "Pink"
        case .graphite: "Graphite"
        }
    }

    /// The colour per theme; nil for `.system`, which the app reads from macOS. Each reaches 4.5:1
    /// on the surface and the bubble of its theme as it is (`AccentPaletteTests`).
    public var swatch: (light: SRGB, dark: SRGB)? {
        switch self {
        case .system: nil
        case .violet: (SRGB(hex: 0x6C5CE7), SRGB(hex: 0x8B7CF6))
        case .blue: (SRGB(hex: 0x2563EB), SRGB(hex: 0x5B8CFF))
        case .teal: (SRGB(hex: 0x0E7C86), SRGB(hex: 0x2EC4D6))
        case .green: (SRGB(hex: 0x1A7F37), SRGB(hex: 0x46D16B))
        case .orange: (SRGB(hex: 0xC2410C), SRGB(hex: 0xF2A93B))
        case .red: (SRGB(hex: 0xD93B3B), SRGB(hex: 0xF26B6B))
        case .pink: (SRGB(hex: 0xC0267A), SRGB(hex: 0xF472B6))
        case .graphite: (SRGB(hex: 0x5A5A62), SRGB(hex: 0xA1A1AA))
        }
    }
}

/// The two themes, as the accent sees them: what it is drawn on and how strongly it tints.
public enum AccentAppearance: CaseIterable, Sendable {
    case light, dark

    /// `Theme.surface`.
    public var surface: SRGB { self == .light ? .white : SRGB(hex: 0x121212) }
    /// `Theme.bubbleBackground` (cards, the composer).
    public var bubble: SRGB { self == .light ? .white : SRGB(hex: 0x1F1F1F) }
    /// What accent text is drawn on: the surface and the bubble.
    public var backgrounds: [SRGB] { self == .light ? [surface] : [surface, bubble] }
    /// Which way a colour is pushed for more contrast: darker on light, lighter on dark.
    var pushToward: SRGB { self == .light ? .black : .white }
    /// How much accent tints a code chip and the user's prompt, over the surface. Chosen so the
    /// default violet reproduces the tints Admiral shipped with.
    var chipAmount: Double { self == .light ? 0.12 : 0.21 }
    var promptAmount: Double { self == .light ? 0.075 : 0.14 }
}

/// One of the colours `AccentTokens` derives (Sendable, unlike a key path, for colour providers).
public enum AccentToken: CaseIterable, Sendable {
    case accent, onAccent, chipBackground, chipText, promptBackground
}

/// Everything drawn from the accent in one theme.
public struct AccentTokens: Equatable, Sendable {
    /// Links, mentions, selected options, the send button, focus borders.
    public let accent: SRGB
    /// A label or glyph on an accent fill.
    public let onAccent: SRGB
    /// Inline `code` chips.
    public let chipBackground: SRGB
    public let chipText: SRGB
    /// The user's prompt bubble.
    public let promptBackground: SRGB

    /// `base` made readable as text in `appearance` (unchanged when it already is), plus its
    /// tints. The label on it is white where white reaches 3:1 (`GlyphContrast`), else near-black.
    public static func make(_ base: SRGB, for appearance: AccentAppearance) -> AccentTokens {
        let accent = AccentPalette.readable(base, on: appearance.backgrounds, toward: appearance.pushToward)
        let chip = appearance.surface.mixed(with: accent, amount: appearance.chipAmount)
        let whiteReads = GlyphContrast.whiteReads(linearRed: SRGB.linear(accent.red),
                                                  linearGreen: SRGB.linear(accent.green),
                                                  linearBlue: SRGB.linear(accent.blue))
        return AccentTokens(
            accent: accent, onAccent: whiteReads ? .white : SRGB(hex: 0x121212),
            chipBackground: chip,
            chipText: AccentPalette.readable(accent, on: [chip], toward: appearance.pushToward),
            promptBackground: appearance.surface.mixed(with: accent, amount: appearance.promptAmount))
    }

    public subscript(token: AccentToken) -> SRGB {
        switch token {
        case .accent: accent
        case .onAccent: onAccent
        case .chipBackground: chipBackground
        case .chipText: chipText
        case .promptBackground: promptBackground
        }
    }
}

public enum AccentPalette {
    /// WCAG AA for body text: links and mentions are text.
    public static let textContrast = 4.5

    /// `color` pushed toward `toward` in 5 % steps until it reaches `textContrast` on every
    /// background, the first step that does. Unchanged when it already reads, which a palette
    /// colour always does. Twenty steps reach `toward` itself.
    public static func readable(_ color: SRGB, on backgrounds: [SRGB], toward: SRGB) -> SRGB {
        func reads(_ c: SRGB) -> Bool { backgrounds.allSatisfy { c.contrast(with: $0) >= textContrast } }
        var out = color
        var step = 0
        while !reads(out), step < 20 {
            step += 1
            out = color.mixed(with: toward, amount: Double(step) * 0.05)
        }
        return out
    }
}
