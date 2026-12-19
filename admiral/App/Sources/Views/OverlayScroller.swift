import SwiftUI
import AppKit

extension View {
    /// Inside a horizontal `ScrollView` (on its content): give that scroll view a thin overlay
    /// scroller, whatever System Settings says about scroll bars, shown while it scrolls and when
    /// the pointer comes over it. It takes no layout space, so the content's height never changes
    /// (see `OverlayScrollerView`). Pair it with `showsIndicators: false`.
    func overlayHorizontalScroller() -> some View {
        background(OverlayScroller())
    }
}

private struct OverlayScroller: NSViewRepresentable {
    func makeNSView(context: Context) -> OverlayScrollerView { OverlayScrollerView() }
    func updateNSView(_ view: OverlayScrollerView, context: Context) { view.apply() }
}

/// Sits behind the scroll view's content and sets up the scroll view that encloses it: overlay
/// style, a horizontal scroller.
///
/// Why this order of things: SwiftUI's own scroller (`showsIndicators: true`) follows the system
/// style, and with legacy scroll bars (a mouse attached) it adds its 17 pt scroller a layout pass
/// after the view first sizes — late growth that, in a page loaded above the reader, moved them
/// 17 pt per table. With `showsIndicators: false` SwiftUI sizes the view with no scroller; this
/// view then turns an overlay scroller on once it is in a window, which AppKit draws over the
/// content, so nothing is re-measured. AppKit resets a scroll view's style when the system's
/// preference changes: observed (and the properties watched) and set back at once, before any
/// layout could see a legacy scroller.
final class OverlayScrollerView: NSView {
    private weak var scrollView: NSScrollView?
    private var observations: [NSKeyValueObservation] = []
    private var tracking: NSTrackingArea?

    override init(frame: NSRect) {
        super.init(frame: frame)
        NotificationCenter.default.addObserver(
            self, selector: #selector(preferredStyleChanged),
            name: NSScroller.preferredScrollerStyleDidChangeNotification, object: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    /// Never in the way of a click or a text selection.
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        apply()
    }

    @objc private func preferredStyleChanged() { apply() }

    /// Finds the enclosing scroll view (watching it from then on) and sets it up.
    func apply() {
        guard window != nil, let enclosing = enclosingScrollView else { return }
        if scrollView !== enclosing {
            scrollView = enclosing
            observations = [
                enclosing.observe(\.scrollerStyle) { view, _ in MainActor.assumeIsolated { Self.configure(view) } },
                enclosing.observe(\.hasHorizontalScroller) { view, _ in
                    MainActor.assumeIsolated { Self.configure(view) }
                },
            ]
        }
        Self.configure(enclosing)
    }

    /// Writes only what differs, so the observers above end on the next call.
    private static func configure(_ view: NSScrollView) {
        if view.scrollerStyle != .overlay { view.scrollerStyle = .overlay }
        if !view.hasHorizontalScroller { view.hasHorizontalScroller = true }
    }

    // The pointer coming over the content shows the scroller, as it does over a trackpad's
    // overlay scrollers, so a mouse user finds it without scrolling first.
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: .zero,
                                  options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
                                  owner: self, userInfo: nil)
        addTrackingArea(area)
        tracking = area
    }

    override func mouseEntered(with event: NSEvent) {
        scrollView?.flashScrollers()
    }

    /// An overlay scroller's thickness: the room a fade at the trailing edge leaves it.
    static var thickness: CGFloat { NSScroller.scrollerWidth(for: .regular, scrollerStyle: .overlay) }
}
