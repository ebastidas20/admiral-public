import Foundation

/// Settings → Appearance "Sidebar position". Read from the app's profile-aware store defaults,
/// so a probe can flip it without touching the real instance.
public enum SidebarPosition: String, CaseIterable, Sendable {
    case left, right

    public static let key = "admiral.appearance.sidebarPosition"

    /// A stored value wins; missing or unknown is `.left`, what Admiral always did.
    public static func stored(in defaults: UserDefaults) -> SidebarPosition {
        defaults.string(forKey: key).flatMap(SidebarPosition.init(rawValue:)) ?? .left
    }
}

/// The window's panes left to right, and which pane each end of the toolbar toggles. Decided
/// once from the sidebar position, so `RootView`, its toolbar, the palette and the sidebar's
/// popovers never re-ask which side the sidebar is on.
public struct WindowLayout: Equatable, Sendable {
    public enum Pane: String, Hashable, Sendable { case sidebar, detail, activity, footprint }
    public enum Side: Equatable, Sendable { case left, right }

    public let sidebarSide: Side

    public init(_ position: SidebarPosition) {
        sidebarSide = position == .left ? .left : .right
    }

    /// Left to right. Footprint sits opposite the sidebar, at the outer edge, and Activity between
    /// it and the detail; a hidden pane is left out.
    public func panes(footprint: Bool, activity: Bool = false) -> [Pane] {
        var leftToRight: [Pane] = [.sidebar, .detail]
        if activity { leftToRight.append(.activity) }
        if footprint { leftToRight.append(.footprint) }
        return sidebarSide == .left ? leftToRight : leftToRight.reversed()
    }

    /// The toolbar's leading button toggles the pane at the window's left edge…
    public var leadingToggle: Pane { sidebarSide == .left ? .sidebar : .footprint }
    /// …and its last trailing button the one at the right edge.
    public var trailingToggle: Pane { sidebarSide == .left ? .footprint : .sidebar }

    /// The side `pane` is drawn on: the sidebar on its own, everything else opposite it.
    public func side(of pane: Pane) -> Side {
        guard pane != .sidebar else { return sidebarSide }
        return sidebarSide == .left ? .right : .left
    }
}
