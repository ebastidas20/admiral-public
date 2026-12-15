import AppKit
import SwiftUI

/// The Dock icon carries the tabs' amber "!" while any tab needs the user. macOS's own badge
/// (`badgeLabel`) is always red, so the tile is drawn: the app icon with the same badge.
@MainActor
enum DockAttention {
    static func show(_ on: Bool) {
        let tile = NSApp.dockTile
        if on {
            let view = NSHostingView(rootView: DockAttentionTile(icon: NSApp.applicationIconImage))
            view.frame = NSRect(origin: .zero, size: tile.size)
            tile.contentView = view
        } else {
            tile.contentView = nil
        }
        tile.display()
    }
}

/// The app icon with the amber "!" at its top-right, where the Dock puts a badge.
struct DockAttentionTile: View {
    let icon: NSImage

    var body: some View {
        GeometryReader { geo in
            let side = min(geo.size.width, geo.size.height)
            let d = (side * 0.36).rounded()
            ZStack(alignment: .topTrailing) {
                Image(nsImage: icon).resizable().interpolation(.high)
                ZStack {
                    Circle().fill(AttentionBadge.amber)
                    Text("!").font(.system(size: d * 0.72, weight: .heavy)).foregroundStyle(.black.opacity(0.85))
                }
                .frame(width: d, height: d)
                .shadow(color: .black.opacity(0.35), radius: side * 0.02, y: side * 0.01)
                .padding(side * 0.02)
            }
            .frame(width: geo.size.width, height: geo.size.height)
        }
    }
}
