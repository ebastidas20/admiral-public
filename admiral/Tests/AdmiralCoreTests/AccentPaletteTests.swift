import XCTest
@testable import AdmiralCore

final class AccentPaletteTests: XCTestCase {
    private func base(_ choice: AccentChoice, _ appearance: AccentAppearance) -> SRGB {
        let swatch = choice.swatch!
        return appearance == .light ? swatch.light : swatch.dark
    }

    private func close(_ a: SRGB, _ hex: UInt32, within: Int = 2) -> Bool {
        let b = SRGB(hex: hex)
        return [(a.red, b.red), (a.green, b.green), (a.blue, b.blue)]
            .allSatisfy { abs(Int(($0.0 * 255).rounded()) - Int(($0.1 * 255).rounded())) <= within }
    }

    func testContrastIsWCAGs() {
        XCTAssertEqual(SRGB.white.contrast(with: .black), 21, accuracy: 0.001)
        XCTAssertEqual(SRGB(hex: 0x949494).contrast(with: .white), 3.03, accuracy: 0.01)
        XCTAssertEqual(SRGB(hex: 0x6C5CE7).hex, 0x6C5CE7)
    }

    /// Links and mentions are text: every palette colour reaches AA (4.5:1) on the surface and on
    /// the bubble in its theme, as picked, with nothing adjusted.
    func testEveryPaletteColourReadsAsTextInBothThemesAsPicked() {
        XCTAssertEqual(AccentChoice.palette.count, 8)
        for choice in AccentChoice.palette {
            for appearance in AccentAppearance.allCases {
                let color = base(choice, appearance)
                for background in appearance.backgrounds {
                    XCTAssertGreaterThanOrEqual(color.contrast(with: background), AccentPalette.textContrast,
                                                "\(choice) \(appearance) on \(String(background.hex, radix: 16))")
                }
                XCTAssertEqual(AccentTokens.make(color, for: appearance).accent, color, "\(choice) \(appearance)")
            }
        }
    }

    /// The send arrow and capsule labels (3:1, icons), and code chip text (4.5:1) read too.
    func testWhatSitsOnTheAccentReads() {
        for choice in AccentChoice.palette {
            for appearance in AccentAppearance.allCases {
                let tokens = AccentTokens.make(base(choice, appearance), for: appearance)
                XCTAssertGreaterThanOrEqual(tokens.onAccent.contrast(with: tokens.accent), 3, "\(choice) \(appearance)")
                XCTAssertGreaterThanOrEqual(tokens.chipText.contrast(with: tokens.chipBackground),
                                            AccentPalette.textContrast, "\(choice) \(appearance)")
            }
        }
    }

    /// The system accent is whatever the user picked in macOS: a yellow is pushed to a readable
    /// gold on light and kept on dark, where it already reads.
    func testASystemAccentThatDoesNotReadIsAdjustedOnlyWhereItMustBe() {
        let light = AccentTokens.make(SRGB(hex: 0xFFC600), for: .light)
        XCTAssertGreaterThanOrEqual(light.accent.contrast(with: .white), AccentPalette.textContrast)
        XCTAssertNotEqual(light.accent, SRGB(hex: 0xFFC600))
        XCTAssertEqual(AccentTokens.make(SRGB(hex: 0xFFD60A), for: .dark).accent, SRGB(hex: 0xFFD60A))
    }

    /// Adjusted just enough: macOS blue on light needs two 5 % steps toward black, not more.
    func testTheAdjustmentStopsAtTheFirstReadableStep() {
        let blue = SRGB(hex: 0x007AFF)
        XCTAssertEqual(AccentTokens.make(blue, for: .light).accent.hex, blue.mixed(with: .black, amount: 0.1).hex)
        XCTAssertLessThan(blue.mixed(with: .black, amount: 0.05).contrast(with: .white), AccentPalette.textContrast)
    }

    /// Violet tinted the same way reproduces the hand-picked tints Admiral shipped with.
    func testVioletKeepsTodaysTints() {
        let light = AccentTokens.make(base(.violet, .light), for: .light)
        let dark = AccentTokens.make(base(.violet, .dark), for: .dark)
        XCTAssertTrue(close(light.chipBackground, 0xEDEBFB), String(light.chipBackground.hex, radix: 16))
        XCTAssertTrue(close(dark.chipBackground, 0x2C2942), String(dark.chipBackground.hex, radix: 16))
        XCTAssertTrue(close(light.promptBackground, 0xF4F2FD), String(light.promptBackground.hex, radix: 16))
        XCTAssertTrue(close(dark.promptBackground, 0x232331), String(dark.promptBackground.hex, radix: 16))
        XCTAssertEqual(light.onAccent, .white)
        XCTAssertEqual(dark.onAccent, .white)
    }

    func testTheStoredChoiceWinsAndMissingIsViolet() throws {
        let suite = "accent-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        XCTAssertEqual(AccentChoice.stored(in: defaults), .violet)
        defaults.set("teal", forKey: AccentChoice.key)
        XCTAssertEqual(AccentChoice.stored(in: defaults), .teal)
        defaults.set("system", forKey: AccentChoice.key)
        XCTAssertEqual(AccentChoice.stored(in: defaults), .system)
        defaults.set("plaid", forKey: AccentChoice.key)
        XCTAssertEqual(AccentChoice.stored(in: defaults), .violet)
        XCTAssertNil(AccentChoice.system.swatch)
    }
}
