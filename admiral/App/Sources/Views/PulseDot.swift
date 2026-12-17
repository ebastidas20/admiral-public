import SwiftUI
import AppKit
import QuartzCore

/// The amber dot that breathes while an agent works (the Working capsule): full to 35% opacity
/// and back, 0.6 s each way, ease-in-out.
///
/// Animated by Core Animation (`PulseDotView`): the fade runs in the render server, so it costs
/// the app no SwiftUI update and no window layout per frame. (It was a `repeatForever` SwiftUI
/// animation, which re-laid out the whole window — the chat column with it — every display
/// frame while the capsule showed.)
struct PulseDot: View {
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        PulseDotLayer(dark: colorScheme == .dark)
            .frame(width: PulseDotView.diameter, height: PulseDotView.diameter)
            .accessibilityHidden(true)
    }
}

private struct PulseDotLayer: NSViewRepresentable {
    let dark: Bool

    func makeNSView(context: Context) -> PulseDotView { PulseDotView() }

    func updateNSView(_ view: PulseDotView, context: Context) { view.dark = dark }
}

/// One circle layer with one opacity animation, added once (and again only if AppKit dropped it).
final class PulseDotView: NSView {
    static let diameter: CGFloat = 8
    private static let animationKey = "pulse"
    private let dot = CAShapeLayer()

    /// The theme Admiral draws in (from SwiftUI's colour scheme, which follows a pinned theme
    /// where the system appearance would not): the amber is resolved against it.
    var dark = true {
        didSet { if dark != oldValue { applyColor() } }
    }

    init() {
        super.init(frame: NSRect(x: 0, y: 0, width: Self.diameter, height: Self.diameter))
        wantsLayer = true
        dot.path = CGPath(ellipseIn: CGRect(x: 0, y: 0, width: Self.diameter, height: Self.diameter), transform: nil)
        dot.frame = CGRect(x: 0, y: 0, width: Self.diameter, height: Self.diameter)
        layer?.addSublayer(dot)
        applyColor()
        animate()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        dot.position = CGPoint(x: bounds.midX, y: bounds.midY)
        CATransaction.commit()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        dot.contentsScale = window?.backingScaleFactor ?? 2
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil, dot.animation(forKey: Self.animationKey) == nil { animate() }
    }

    private func applyColor() {
        let appearance = NSAppearance(named: dark ? .darkAqua : .aqua) ?? NSApp.effectiveAppearance
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        dot.fillColor = Theme.resolved(Theme.busyAmberNS, in: appearance).cgColor
        CATransaction.commit()
    }

    private func animate() {
        let pulse = CABasicAnimation(keyPath: "opacity")
        pulse.fromValue = 1
        pulse.toValue = 0.35
        pulse.duration = 0.6
        pulse.autoreverses = true
        pulse.repeatCount = .infinity
        pulse.isRemovedOnCompletion = false
        pulse.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        dot.add(pulse, forKey: Self.animationKey)
    }
}
