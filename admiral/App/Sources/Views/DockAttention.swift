import AppKit
import SwiftUI

/// The Dock icon carries an amber count of the tabs that need the user (the tabs' "!").
/// macOS's own badge (`badgeLabel`) is always red, so the tile is drawn: the app icon with the badge.
@MainActor
enum DockAttention {
    /// 0 = the plain icon.
    static func show(count: Int) {
        let tile = NSApp.dockTile
        if count > 0 {
            let view = NSHostingView(rootView: DockAttentionTile(icon: NSApp.applicationIconImage, count: count))
            view.frame = NSRect(origin: .zero, size: tile.size)
            tile.contentView = view
        } else {
            tile.contentView = nil
        }
        tile.display()
    }
}

/// The app icon with the amber count at its top-right, where the Dock puts a badge.
struct DockAttentionTile: View {
    let icon: NSImage
    var count: Int = 1

    /// Up to 99, then "99+", the way Mail caps its unread count.
    private var text: String { count > 99 ? "99+" : "\(count)" }

    var body: some View {
        GeometryReader { geo in
            let side = min(geo.size.width, geo.size.height)
            let d = (side * 0.36).rounded()
            ZStack(alignment: .topTrailing) {
                Image(nsImage: icon).resizable().interpolation(.high)
                // A circle for one digit, a capsule that widens for more.
                Text(text).font(.system(size: d * 0.62, weight: .heavy)).monospacedDigit()
                    .foregroundStyle(.black.opacity(0.85))
                    .padding(.horizontal, text.count > 1 ? d * 0.2 : 0)
                    .frame(minWidth: d, minHeight: d, maxHeight: d)
                    .background(Capsule().fill(AttentionBadge.amber))
                    .shadow(color: .black.opacity(0.35), radius: side * 0.02, y: side * 0.01)
                    .padding(side * 0.02)
            }
            .frame(width: geo.size.width, height: geo.size.height)
        }
    }
}
