import SwiftUI
import AppKit
import QuartzCore

/// The amber dot that breathes while an agent works (the Working capsule): full to 35% opacity
/// and back, 0.6 s each way, ease-in-out — still, at full, under Reduce Motion.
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
        applyMotion()
        ReduceMotion.observe(self, #selector(motionPreferenceChanged))
    }

    @objc private func motionPreferenceChanged() { applyMotion() }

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
        if window != nil { applyMotion() }
    }

    private func applyColor() {
        let appearance = NSAppearance(named: dark ? .darkAqua : .aqua) ?? NSApp.effectiveAppearance
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        dot.fillColor = Theme.resolved(Theme.busyAmberNS, in: appearance).cgColor
        CATransaction.commit()
    }

    /// The pulse, on or off: off under Reduce Motion (the dot then stays full), else on — added
    /// only where it is missing.
    private func applyMotion() {
        if ReduceMotion.isOn {
            dot.removeAnimation(forKey: Self.animationKey)
            return
        }
        guard dot.animation(forKey: Self.animationKey) == nil else { return }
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

/// The system's Reduce Motion setting, for the Core Animation loops (`CometRingView`,
/// `PulseDotView`): read when a loop would be added, and observed so a change applies at once.
enum ReduceMotion {
    static var isOn: Bool { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }

    /// Calls `selector` on `observer` whenever the accessibility display options change. Removed
    /// with the observer (selector-based observers need no explicit removal).
    static func observe(_ observer: NSObject, _ selector: Selector) {
        NSWorkspace.shared.notificationCenter.addObserver(
            observer, selector: selector,
            name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil)
    }
}
