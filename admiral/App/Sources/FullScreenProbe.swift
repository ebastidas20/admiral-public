import AppKit
import AdmiralCore

/// `-probeFullScreen <proof>`: in full screen the header keeps the theme's surface color — writes
/// PASS/FAIL lines plus a dump of the toolbar's view tree, then quits. Run it isolated
/// (`ADMIRAL_SUPPORT_DIR` + a unique `ADMIRAL_PROFILE`); put `"stealthTheme": true` in that
/// support dir's config.json to check the Stealth palette.
///
/// Full screen moves the toolbar out of the main window into a separate titlebar window, so the
/// fill RootView paints behind the panes no longer reaches it and the header falls back to the
/// system's toolbar material — a gray band only a full-screen window shows.
extension AppModel {
    func runFullScreenProbe(proof: String) {
        Task { @MainActor in
            var lines: [String] = []
            func check(_ name: String, _ ok: Bool, _ detail: String) {
                lines.append("\(ok ? "PASS" : "FAIL")  \(name) — \(detail)")
            }
            func finish() -> Never {
                let failed = lines.contains { $0.hasPrefix("FAIL") }
                lines.insert("fullscreen: \(failed ? "FAIL" : "PASS")", at: 0)
                try? (lines.joined(separator: "\n") + "\n").write(toFile: proof, atomically: true, encoding: .utf8)
                exit(failed ? 1 : 0)
            }
            func hex(_ c: NSColor?) -> String {
                guard let c = c?.usingColorSpace(.sRGB) else { return "none" }
                return String(format: "#%02X%02X%02X", Int((c.redComponent * 255).rounded()),
                              Int((c.greenComponent * 255).rounded()), Int((c.blueComponent * 255).rounded()))
            }
            func dump(_ v: NSView, _ depth: Int) {
                var info = "\(String(repeating: "  ", count: depth))\(type(of: v)) \(NSStringFromRect(v.frame))"
                if v.isHidden { info += " hidden" }
                if let fx = v as? NSVisualEffectView {
                    info += " fx(material=\(fx.material.rawValue) state=\(fx.state.rawValue) blend=\(fx.blendingMode.rawValue))"
                }
                if let bg = v.layer?.backgroundColor, let c = NSColor(cgColor: bg) { info += " layer=\(hex(c))" }
                lines.append("TREE  " + info)
                v.subviews.forEach { dump($0, depth + 1) }
            }

            var found: NSWindow?
            for _ in 0..<40 {
                found = NSApp.windows.first { $0.toolbar != nil && $0.isVisible }
                if found != nil { break }
                try? await Task.sleep(for: .milliseconds(250))
            }
            guard let window = found else {
                check("window", false, "no window with a toolbar appeared")
                finish()
            }
            NSApp.activate()
            window.makeKeyAndOrderFront(nil)
            try? await Task.sleep(for: .seconds(1))
            // The first request can be dropped while the window is still settling: ask again.
            for _ in 0..<3 where !window.styleMask.contains(.fullScreen) {
                window.toggleFullScreen(nil)
                for _ in 0..<20 where !window.styleMask.contains(.fullScreen) {
                    try? await Task.sleep(for: .milliseconds(250))
                }
            }
            try? await Task.sleep(for: .seconds(2))
            check("window is full screen", window.styleMask.contains(.fullScreen), "styleMask=\(window.styleMask.rawValue)")

            func checkHeader(_ label: String) {
                let surface = hex(Theme.resolved(Theme.surfaceNS, in: window.effectiveAppearance))
                let toolbarWindow = NSApp.windows.first {
                    String(describing: type(of: $0)) == "NSToolbarFullScreenWindow"
                }
                guard let host = toolbarWindow?.contentView?.superview else {
                    check("\(label): toolbar window", false, "no NSToolbarFullScreenWindow — AppKit changed how it hosts the toolbar")
                    return
                }
                if label == "first" { dump(host, 0) }
                // The whole toolbar window is header; sample it away from the leading button and title.
                guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else {
                    check("\(label): header render", false, "could not render the header")
                    return
                }
                host.cacheDisplay(in: host.bounds, to: rep)
                try? rep.representation(using: .png, properties: [:])?
                    .write(to: URL(fileURLWithPath: proof + ".\(label).png"))
                let xs = [0.45, 0.6, 0.75].map { Int(Double(rep.pixelsWide) * $0) }
                let colors = Set(xs.map { hex(rep.colorAt(x: $0, y: rep.pixelsHigh / 2)) })
                // The pane just below the header, captured the same way (the capture shifts colors,
                // so the header is compared with a pane pixel rather than with the hex of `surface`).
                var pane = "none"
                if let frame = window.contentView?.superview {
                    let strip = NSRect(x: 0, y: window.contentLayoutRect.maxY - 30, width: frame.bounds.width, height: 20)
                    if let paneRep = frame.bitmapImageRepForCachingDisplay(in: strip) {
                        frame.cacheDisplay(in: strip, to: paneRep)
                        pane = hex(paneRep.colorAt(x: Int(Double(paneRep.pixelsWide) * 0.75), y: paneRep.pixelsHigh / 2))
                    }
                }
                check("\(label): full-screen header shows the pane color", colors == [pane],
                      "header \(colors.sorted()), pane \(pane), surface \(surface)")
            }

            // No theme switching here: `themeMode` lives in UserDefaults.standard, which an
            // isolation profile does not separate, so cycling it would change the real app's theme.
            checkHeader("first")
            // The Stealth flag lives in the isolated support dir's config.json, so flipping it is
            // safe; it re-themes and rebuilds the toolbar, which must not bring the gray back.
            // Checked after a round trip only: mid-trip the full-screen toolbar keeps the old
            // palette's color until full screen is left (known, not gray).
            var features = config.features
            features.stealthTheme.toggle()
            updateFeatures(features)
            try? await Task.sleep(for: .seconds(2))
            features.stealthTheme.toggle()
            updateFeatures(features)
            try? await Task.sleep(for: .seconds(2))
            checkHeader("stealth-round-trip")
            // Leave full screen before quitting, or the next launch of this bundle id (another
            // probe, or the real app) reopens its window in full screen.
            window.toggleFullScreen(nil)
            for _ in 0..<40 where window.styleMask.contains(.fullScreen) {
                try? await Task.sleep(for: .milliseconds(250))
            }
            try? await Task.sleep(for: .seconds(1))
            finish()
        }
    }
}
