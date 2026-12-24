import SwiftUI
import AppKit
import QuartzCore

/// A thin comet that walks clockwise around a session's avatar while it's actively working
/// (`.busy`). The rounded square stays static (axis-aligned, corners aligned with the avatar);
/// a comet with a bright cyan head and a smoothly fading blue tail travels its border and
/// wraps seamlessly each loop.
///
/// The fade is built from many stroked layers that share one animated dash-phase, so they move
/// in lockstep as a single comet. Every layer's "on" segment starts at the same point and runs
/// a different length: the long faint layers form the tail, the short bright ones the head.
/// Keeping the shared edge at the *start* (not the far end) keeps the bright head on the
/// cleanly-wrapping edge, so the tail never tears at the seam. To travel clockwise the ring is
/// mirrored horizontally — the square is symmetric, so the flip is invisible except that the
/// natural counter-clockwise motion becomes clockwise, with the head still leading.
///
/// Drawn and animated by Core Animation (`CometRingView`): the dash phase runs in the render
/// server, so a spinning ring costs the app no SwiftUI update and no window layout per frame.
/// (It was a `repeatForever` SwiftUI animation, which re-laid out the whole window every display
/// frame while any tab was busy.) Under Reduce Motion it sits still. Decorative — never intercepts
/// clicks, mounted only while busy.
struct CometRing: View {
    var size: CGFloat
    var lineWidth: CGFloat = 1.5

    var body: some View {
        CometRingLayer(size: size, lineWidth: lineWidth)
            .frame(width: size, height: size)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}

private struct CometRingLayer: NSViewRepresentable {
    let size: CGFloat
    let lineWidth: CGFloat

    func makeNSView(context: Context) -> CometRingView { CometRingView(size: size, lineWidth: lineWidth) }

    func updateNSView(_ view: CometRingView, context: Context) {
        view.configure(size: size, lineWidth: lineWidth)
    }
}

/// The comet's layers. Built once per size; the one animation (`lineDashPhase`, 0 → perimeter,
/// 1.3 s, linear, forever) is shared by every stroke through their container's sublayers.
final class CometRingView: NSView {
    static let layerCount = 14
    static let glowCount = 6
    static let loop: CFTimeInterval = 1.3
    private static let animationKey = "comet"

    private let ring = CALayer()
    private var strokes: [CAShapeLayer] = []
    private var glows: [CAShapeLayer] = []
    private var size: CGFloat = 0
    private var lineWidth: CGFloat = 0
    private var perimeter: CGFloat = 0

    init(size: CGFloat, lineWidth: CGFloat) {
        super.init(frame: NSRect(x: 0, y: 0, width: size, height: size))
        wantsLayer = true
        layer?.masksToBounds = false
        layer?.addSublayer(ring)
        configure(size: size, lineWidth: lineWidth)
        ReduceMotion.observe(self, #selector(motionPreferenceChanged))
    }

    @objc private func motionPreferenceChanged() { applyMotion() }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    /// The geometry for `size`: a no-op unless it changed.
    func configure(size: CGFloat, lineWidth: CGFloat) {
        guard size != self.size || lineWidth != self.lineWidth else { return }
        self.size = size
        self.lineWidth = lineWidth
        build()
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        ring.position = CGPoint(x: bounds.midX, y: bounds.midY)
        CATransaction.commit()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        let scale = window?.backingScaleFactor ?? 2
        for shape in strokes + glows { shape.contentsScale = scale }
    }

    /// Animations stay on a layer through a move between windows, but not through every AppKit
    /// teardown: re-add it if it went.
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil { applyMotion() }
    }

    private func build() {
        let radius = size * 0.28
        let perimeter = 4 * (size - 2 * radius) + 2 * .pi * radius
        self.perimeter = perimeter
        let tailLength = perimeter * 0.32   // full comet length (faint tail → bright head)
        let headLength = perimeter * 0.04   // the bright tip
        // The same path SwiftUI strokes for `RoundedRectangle(.continuous)`, so the start point,
        // direction and corner curve match the shape the comet always walked.
        let rect = CGRect(x: 0, y: 0, width: size, height: size)
        let path = RoundedRectangle(cornerRadius: radius, style: .continuous).path(in: rect).cgPath
        let scale = window?.backingScaleFactor ?? 2

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        ring.sublayers?.forEach { $0.removeFromSuperlayer() }
        strokes = []
        glows = []
        ring.bounds = rect
        ring.position = CGPoint(x: bounds.midX, y: bounds.midY)
        // SwiftUI's path is y-down and the comet ran mirrored on x; this layer is y-up. A half turn
        // is both flips at once: the path reads as SwiftUI drew it, mirrored → clockwise.
        ring.transform = CATransform3DMakeScale(-1, -1, 1)

        func stroke(length: CGFloat, width: CGFloat, color: CGColor) -> CAShapeLayer {
            let shape = CAShapeLayer()
            shape.frame = rect
            shape.path = path
            shape.fillColor = nil
            shape.strokeColor = color
            shape.lineWidth = width
            shape.lineCap = .round
            shape.lineDashPattern = [NSNumber(value: Double(length)), NSNumber(value: Double(perimeter - length))]
            shape.contentsScale = scale
            ring.addSublayer(shape)
            return shape
        }
        // The glow: the old drop shadow (head colour at 50%, 2.5 pt blur) as faint strokes stacked
        // round the head, each wider and shorter than the last, so the halo fades out from the tip.
        // A CA shadow would need an offscreen pass every frame (its shape moves, so no static
        // `shadowPath` can describe it); strokes cost nothing extra.
        for j in 0..<Self.glowCount {
            let k = CGFloat(j + 1) / CGFloat(Self.glowCount)   // 0 → 1: narrow and long → wide and short
            let length = headLength + (tailLength * 0.55 - headLength) * (1 - k)
            glows.append(stroke(length: length, width: lineWidth + 4.5 * k, color: Self.cometColor(1, alpha: 0.075)))
        }
        // Longest + faintest first (drawn under), shortest + brightest last (on top). Their
        // transparencies composite into a smooth bright-head-to-faint-tail gradient.
        for i in 0..<Self.layerCount {
            let t = CGFloat(i) / CGFloat(Self.layerCount - 1)   // 0 = tail end, 1 = head
            strokes.append(stroke(length: tailLength + (headLength - tailLength) * t, width: lineWidth,
                                  color: Self.cometColor(t, alpha: 0.05 + 0.95 * t * t)))   // eased fade
        }
        CATransaction.commit()
        applyMotion()
    }

    /// The walk, on or off: off under Reduce Motion (the comet then sits still at its start),
    /// else on — added only where it is missing, so a running loop is never restarted.
    private func applyMotion() {
        let shapes = glows + strokes
        if ReduceMotion.isOn {
            shapes.forEach { $0.removeAnimation(forKey: Self.animationKey) }
            return
        }
        guard shapes.contains(where: { $0.animation(forKey: Self.animationKey) == nil }) else { return }
        // One loop forever. Each stroke carries the same animation, started at the same time, so
        // they move in lockstep.
        let begin = CACurrentMediaTime()
        for shape in shapes {
            let walk = CABasicAnimation(keyPath: "lineDashPhase")
            walk.fromValue = 0
            walk.toValue = perimeter
            walk.duration = Self.loop
            walk.repeatCount = .infinity
            walk.isRemovedOnCompletion = false
            walk.beginTime = begin
            walk.timingFunction = CAMediaTimingFunction(name: .linear)
            shape.add(walk, forKey: Self.animationKey)
        }
    }

    /// Tail (blue) → head (bright cyan tipping toward white). Fixed colours: the comet looks the
    /// same in both themes, as it always did.
    static func cometColor(_ t: CGFloat, alpha: CGFloat) -> CGColor {
        CGColor(srgbRed: 0.20 + (0.55 - 0.20) * t, green: 0.45 + (0.95 - 0.45) * t, blue: 1.0, alpha: alpha)
    }
}
