import AppKit
import QuartzCore
import SwiftUI
import AdmiralCore

/// Probe-only counters, bumped from the views a scroll pass exercises. A plain increment: cheap
/// enough to leave in, and read only by `-probeChatScroll`.
enum PerfCounters {
    nonisolated(unsafe) static var chatBody = 0
    nonisolated(unsafe) static var statusBarPlans = 0
    /// Overlay-scroller set-ups run (`OverlayScrollerView`), and hover flags made (`HoverFlag`);
    /// reported per pass on the integration branch's probe.
    nonisolated(unsafe) static var overlayConfigures = 0
    nonisolated(unsafe) static var hoverFlags = 0

    @discardableResult static func countChatBody() -> Bool { chatBody += 1; return true }
}

/// `-probeChatScroll <dir>`: how smoothly the Chat view scrolls a long conversation (measured, never
/// judged), then whether scrolling still behaves (asserted, `assertScrolling`).
///
/// Seeds an ACP tab (no agent) whose mirror is a copy of the transcript at
/// `ADMIRAL_SCROLL_FIXTURE`, shows it in the real window at 1400×900 with the sidebar, then
/// scrolls it from the bottom up through the loaded content (paging older pages in as a reader
/// would) and back down, ~1500 pt/s for ~10 s each way. It moves the chat's `NSScrollView` clip
/// view once per display frame (`clip.scroll(to:)` + `reflectScrolledClipView`) — what
/// `NSScrollView.scrollWheel` does with each wheel delta, so SwiftUI sees the same bounds changes
/// and geometry callbacks as a real scroll, at a steady, repeatable speed (wheel events are
/// coalesced and their momentum varies). Frame pacing comes from the view's display link:
/// the interval between the vsync timestamps of consecutive callbacks, so a main thread busy past
/// a vsync shows as a long interval. "dropped" is the share of intervals over 1.5 vsyncs (a missed
/// frame at the display's own rate); the 16.7 / 33 ms shares are fixed thresholds.
///
/// Two scenarios: (A) idle — no busy tab; (B) busy — a second tab in the sidebar and the selected
/// tab are `.busy` (comet rings spin, the Working row's pulse runs). Then the busy ring and the
/// Working capsule are drawn offscreen, dark and light.
///
/// Writes `<dir>/scroll.json`, `<dir>/scroll.txt` (with the PASS / FAIL lines) and the PNGs. Exit 0
/// when it ran and every assertion passed, 1 on any FAIL, 2 when it could not run honestly (no
/// fixture, no window, no scroll view, or the window was never key / visible → INCONCLUSIVE). Run it
/// isolated (`ADMIRAL_SUPPORT_DIR` + a unique `ADMIRAL_PROFILE`) with `open -n`, so it starts frontmost.
extension AppModel {
    func runChatScrollProbe(dir: String) {
        Task { @MainActor in
            try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
            var notes: [String] = []
            func give(up reason: String) -> Never {
                let text = "chat-scroll: INCONCLUSIVE — \(reason)\n" + notes.joined(separator: "\n") + "\n"
                try? text.write(toFile: dir + "/scroll.txt", atomically: true, encoding: .utf8)
                exit(2)
            }
            let env = ProcessInfo.processInfo.environment
            guard env["ADMIRAL_SUPPORT_DIR"].map({ !$0.isEmpty }) == true else {
                give(up: "ADMIRAL_SUPPORT_DIR is not set; refusing to touch the real config")
            }
            guard let fixture = env["ADMIRAL_SCROLL_FIXTURE"], FileManager.default.fileExists(atPath: fixture) else {
                give(up: "no fixture at ADMIRAL_SCROLL_FIXTURE")
            }

            let base = sessions.supportDir
            let sid = UUID().uuidString.lowercased()
            let mirror = TranscriptMirror.url(base: base, session: sid)
            try? FileManager.default.createDirectory(at: mirror.deletingLastPathComponent(),
                                                     withIntermediateDirectories: true)
            try? FileManager.default.removeItem(at: mirror)
            do { try FileManager.default.copyItem(at: URL(fileURLWithPath: fixture), to: mirror) } catch {
                give(up: "could not copy the fixture: \(error.localizedDescription)")
            }

            @MainActor func tab(_ name: String, sid: String?, status: SessionStatus, color: String) -> AgentSession {
                let path = sid.map { TranscriptMirror.url(base: base, session: $0).path }
                var tab = AgentSession(
                    callsign: name, agentType: .acp(agentName: "Probe agent"), cwd: "/path/to/project",
                    claudeSessionID: sid, transcriptPath: path,
                    status: status, avatarColorHex: color, avatarSymbol: "laptopcomputer")
                tab.backend = .acp(agentName: "Probe agent")
                tab.acpSessionID = "acp-\(name)"
                return tab
            }

            var found: NSWindow?
            for _ in 0..<40 {
                found = NSApp.windows.first { $0.toolbar != nil && $0.isVisible }
                if found != nil { break }
                try? await Task.sleep(for: .milliseconds(250))
            }
            guard let window = found else { give(up: "no window with a toolbar appeared") }
            let screen = (window.screen ?? NSScreen.main)?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1400, height: 900)
            let size = NSSize(width: min(1400, screen.width), height: min(900, screen.height))
            window.setFrame(NSRect(x: screen.midX - size.width / 2, y: screen.midY - size.height / 2,
                                   width: size.width, height: size.height), display: true)
            NSApp.activate()
            window.makeKeyAndOrderFront(nil)
            for _ in 0..<50 where !(NSApp.isActive && window.isKeyWindow) {
                try? await Task.sleep(for: .milliseconds(100))
            }

            var scenarios: [[String: Any]] = []
            var summary: [String] = []
            var everKey = true
            var busyTab: AgentSession?
            var busyScroll: NSScrollView?
            let peerSid = UUID().uuidString.lowercased()

            for scenario in ["idle", "busy"] {
                let busy = scenario == "busy"
                // Fresh tabs per scenario (the Chat view is per tab): the selected one reads the
                // fixture, the peer is a second row in the sidebar.
                for old in sessions.sessions { sessions.delete(old.id) }
                let peer = tab("busy-peer", sid: peerSid, status: busy ? .busy : .idle, color: "#3FB68B")
                let main = tab("scroll-me", sid: sid, status: busy ? .busy : .idle, color: "#4C8DFF")
                sessions.register(peer, handle: nil)
                sessions.register(main, handle: nil)
                sessions.refreshChat(main.id)
                selectTerminal(main.id)
                try? await Task.sleep(for: .seconds(2.5))   // the live window reads, opening page fills

                if !(NSApp.isActive && window.isKeyWindow) {
                    NSApp.activate()
                    window.makeKeyAndOrderFront(nil)
                    for _ in 0..<30 where !(NSApp.isActive && window.isKeyWindow) {
                        try? await Task.sleep(for: .milliseconds(100))
                    }
                }
                let key = NSApp.isActive && window.isKeyWindow && window.occlusionState.contains(.visible)
                everKey = everKey && key
                guard let scroll = Self.chatScrollView(in: window) else {
                    give(up: "no chat NSScrollView found in the window (\(scenario))")
                }
                if busy { busyTab = main; busyScroll = scroll }
                notes.append("\(scenario): scroll view \(type(of: scroll)), document "
                    + "\(type(of: scroll.documentView as Any)), flipped \(scroll.documentView?.isFlipped ?? false)")

                var passes: [[String: Any]] = []
                var all = PassResult()
                for direction in ["up", "down"] {
                    let result = await Self.scrollPass(scroll, up: direction == "up", seconds: 10, speed: 1500)
                    passes.append(result.json(name: direction))
                    all.merge(result)
                    try? await Task.sleep(for: .milliseconds(500))
                }
                let stillKey = NSApp.isActive && window.isKeyWindow
                everKey = everKey && stillKey
                var entry = all.json(name: scenario)
                entry["intervalsMs"] = nil   // each pass carries its own
                entry["passes"] = passes
                entry["windowKey"] = key && stillKey
                scenarios.append(entry)
                summary.append(all.line(scenario) + (key && stillKey ? "" : "   [window not key]"))
                for pass in passes {
                    summary.append("    \(pass["name"] ?? "")  frames \(pass["frames"] ?? 0)  "
                        + "scrolled \(pass["scrolledPt"] ?? 0) pt  doc \(pass["docHeightStart"] ?? 0)"
                        + "→\(pass["docHeightEnd"] ?? 0) pt  reachedEnd \(pass["reachedEnd"] ?? false)")
                }
            }

            // Asserted, still in the busy scenario: the reader's place holds through ticks and a new
            // item, paging keeps it, and Jump to latest lands at the bottom (twice).
            var checks: [String] = []
            if let tab = busyTab, let scroll = busyScroll {
                checks = await assertScrolling(tab: tab, scroll: scroll, window: window, mirror: mirror, sid: sid,
                                               dir: dir)
                everKey = everKey && NSApp.isActive && window.isKeyWindow
            } else {
                checks = ["FAIL  asserting phase — no busy tab / scroll view"]
            }
            let failed = checks.contains { $0.hasPrefix("FAIL") }

            // The busy ring and the Working capsule, offscreen, dark and light; then a busy row with
            // the unseen-work badge in the collapsed rail, at three moments of the comet's loop, to
            // see that the comet passes under the badge.
            let ringTab = tab("ring", sid: nil, status: .busy, color: "#4C8DFF")
            var railTab = tab("rail", sid: nil, status: .busy, color: "#4C8DFF")
            railTab.hasUnseenWork = true
            for dark in [true, false] {
                let theme = dark ? "dark" : "light"
                let ok = await renderFrozen(Self.ringSample(ringTab), size: NSSize(width: 300, height: 70),
                                            dark: dark, to: dir + "/ring-\(theme).png")
                notes.append("render ring-\(theme).png: \(ok ? "written" : "FAILED")")
                let rail = SessionRow(session: railTab, collapsed: true, selected: false)
                    .frame(width: 64, height: 50).background(Theme.sidebarBackground)
                for moment in 1...3 {
                    let file = "rail-badge-\(theme)-\(moment).png"
                    let ok = await renderFrozen(rail, size: NSSize(width: 64, height: 50), dark: dark,
                                                settle: .milliseconds(400 * moment), to: dir + "/" + file)
                    notes.append("render \(file): \(ok ? "written" : "FAILED")")
                }
            }
            if let view = window.contentView {
                view.layer.map(Self.freezeAtPresentation)
                let rect = NSRect(x: 0, y: 0, width: min(300, view.bounds.width), height: view.bounds.height)
                if let rep = view.bitmapImageRepForCachingDisplay(in: rect) {
                    view.cacheDisplay(in: rect, to: rep)
                    try? rep.representation(using: .png, properties: [:])?
                        .write(to: URL(fileURLWithPath: dir + "/sidebar-busy.png"))
                    notes.append("render sidebar-busy.png: the real sidebar, busy scenario")
                }
            }

            let verdict = !everKey ? "INCONCLUSIVE (the window was not key / visible throughout)"
                : failed ? "RAN, assertions FAILED" : "RAN, assertions PASS"
            let json: [String: Any] = [
                "verdict": verdict, "window": ["width": window.frame.width, "height": window.frame.height],
                "scenarios": scenarios, "notes": notes, "checks": checks,
            ]
            if let data = try? JSONSerialization.data(withJSONObject: json, options: [.prettyPrinted, .sortedKeys]) {
                try? data.write(to: URL(fileURLWithPath: dir + "/scroll.json"))
            }
            let header = "chat-scroll: \(verdict)  window \(Int(window.frame.width))×\(Int(window.frame.height))\n"
                + "scenario  frames  >16.7ms  >33ms   p50    p95    p99    max   mainCPU  chatBody  barPlans"
                + "  dropped"
            let text = ([header] + summary + [""] + checks + [""] + notes).joined(separator: "\n") + "\n"
            try? text.write(toFile: dir + "/scroll.txt", atomically: true, encoding: .utf8)
            exit(!everKey ? 2 : failed ? 1 : 0)
        }
    }

    /// `view` drawn offscreen, mid-animation: like `renderOffscreen`, but the Core Animation
    /// layers are first set to what they show at this moment (`freezeAtPresentation`), since
    /// `cacheDisplay` draws a layer's model values, not its running animation.
    private func renderFrozen<V: View>(_ view: V, size: NSSize, dark: Bool,
                                       settle: Duration = .milliseconds(800), to path: String) async -> Bool {
        let hosting = NSHostingView(rootView: view.environmentObject(self)
            .environment(\.colorScheme, dark ? .dark : .light)
            .admiralAccent(accentStyle))
        hosting.frame = NSRect(origin: .zero, size: size)
        let window = NSWindow(contentRect: hosting.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        window.contentView = hosting
        hosting.layoutSubtreeIfNeeded()
        try? await Task.sleep(for: settle)   // let the view settle; 800 ms is ~60% into a comet loop
        hosting.layoutSubtreeIfNeeded()
        hosting.layer.map(Self.freezeAtPresentation)
        guard let rep = hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds) else { return false }
        hosting.cacheDisplay(in: hosting.bounds, to: rep)
        guard let png = rep.representation(using: .png, properties: [:]) else { return false }
        return (try? png.write(to: URL(fileURLWithPath: path))) != nil
    }

    /// Every shape layer's dash phase and every layer's opacity set to what its running animation
    /// shows now (the animations keep running; only the drawn model values change).
    private static func freezeAtPresentation(_ layer: CALayer) {
        if let shown = layer.presentation() {
            layer.opacity = shown.opacity
            if let shape = layer as? CAShapeLayer, let phase = (shown as? CAShapeLayer)?.lineDashPhase {
                shape.lineDashPhase = phase
            }
        }
        layer.sublayers?.forEach(freezeAtPresentation)
    }

    /// The asserting phase (busy scenario, after the measured passes). Each line is PASS / FAIL.
    ///
    /// 1. Scrolled ~2000 pt up from the bottom, the reader stays put through 3 s of ticks and a new
    ///    item appended to the mirror (the body re-evaluates with `position` still holding its last
    ///    command, `.bottom`: it must not be re-applied).
    /// 2. Near the top, an older page loads and the reader stays on what they were reading.
    /// 3. Jump to latest (its real button, pressed through accessibility) lands at the bottom; and
    ///    again after scrolling up by hand (the same command twice in a row).
    /// 4. The composer grows to several lines (typed into its text view) and back: a reader at the
    ///    bottom stays at the bottom as the chat's viewport shrinks and grows; one scrolled up is
    ///    not moved.
    /// 5. Tables and code blocks have an overlay horizontal scroller; the chat's scroll view keeps
    ///    the system's style. Draws one wide block mid-scroll (`overlay-scroller.png`).
    private func assertScrolling(tab: AgentSession, scroll: NSScrollView, window: NSWindow,
                                 mirror: URL, sid: String, dir: String) async -> [String] {
        var lines: [String] = []
        func check(_ name: String, _ ok: Bool, _ detail: String) {
            lines.append("\(ok ? "PASS" : "FAIL")  \(name) — \(detail)")
        }
        let clip = scroll.contentView
        var y: CGFloat { clip.bounds.origin.y }
        var docHeight: CGFloat { scroll.documentView?.frame.height ?? 0 }
        /// The furthest down the clip view can go (content insets included).
        var bottomY: CGFloat {
            clip.constrainBoundsRect(NSRect(origin: NSPoint(x: 0, y: 1e9), size: clip.bounds.size)).origin.y
        }
        func f(_ v: CGFloat) -> String { String(format: "%.1f", v) }
        /// The real scroll path, in 20 steps a frame apart (flipped document: up is a smaller y).
        func move(to target: CGFloat) async {
            let from = y
            for i in 1...20 {
                let p = NSPoint(x: 0, y: from + (target - from) * CGFloat(i) / 20)
                clip.scroll(to: clip.constrainBoundsRect(NSRect(origin: p, size: clip.bounds.size)).origin)
                scroll.reflectScrolledClipView(clip)
                try? await Task.sleep(for: .milliseconds(16))
            }
        }
        /// What the app's 1 s tick publishes for the selected tab, done by hand (probes run no timer).
        func tick() {
            sessions.refreshStatuses()
            sessions.refreshChat(tab.id)
            objectWillChange.send()
        }
        /// The Jump to latest button, pressed as VoiceOver would: its own action runs. Found by its
        /// identifier or its label, through `accessibilityChildren` read as `NSObject`s: SwiftUI's
        /// button node does not cast to `NSAccessibilityProtocol` in Swift, so a walk that asks for
        /// that skips it (and everything under it). Polls, since the button shows only once the
        /// scroll view reports the reader is off the bottom. Returns what it pressed, or nil.
        func pressJump() async -> String? {
            func find() -> NSObject? {
                var stack: [Any] = [window.contentView as Any]
                var seen: Set<ObjectIdentifier> = []
                while let element = stack.popLast() {
                    guard let node = element as? NSObject,
                          seen.insert(ObjectIdentifier(node)).inserted else { continue }
                    func string(_ key: String, _ selector: Selector) -> String? {
                        node.responds(to: selector) ? node.value(forKey: key) as? String : nil
                    }
                    let id = string("accessibilityIdentifier",
                                    #selector(NSAccessibilityProtocol.accessibilityIdentifier))
                    let label = string("accessibilityLabel", #selector(NSAccessibilityProtocol.accessibilityLabel))
                    if id == "chat-jump-to-latest" || label == "Jump to latest" { return node }
                    if node.responds(to: #selector(NSAccessibilityProtocol.accessibilityChildren)),
                       let children = node.value(forKey: "accessibilityChildren") as? [Any] {
                        stack.append(contentsOf: children)
                    }
                    if let view = node as? NSView { stack.append(contentsOf: view.subviews) }
                }
                return nil
            }
            for _ in 0..<30 {
                if let button = find() {
                    _ = button.perform(#selector(NSAccessibilityProtocol.accessibilityPerformPress))
                    return String(describing: type(of: button))
                }
                try? await Task.sleep(for: .milliseconds(100))
            }
            return nil
        }

        // Settle at the bottom first (the paged-in history drops a second later), then 2000 pt up.
        await move(to: bottomY)
        try? await Task.sleep(for: .seconds(2))
        await move(to: max(0, bottomY - 2000))
        try? await Task.sleep(for: .milliseconds(500))
        let held = y
        for _ in 0..<3 {
            tick()
            try? await Task.sleep(for: .seconds(1))
        }
        check("the reader stays put through 3 s of ticks", abs(y - held) <= 2, "y \(f(held)) → \(f(y))")
        let before = sessions.chats[tab.id]?.items.count ?? 0
        let writer = TranscriptMirror(url: mirror, sessionID: sid, cwd: "/path/to/project")
        writer.userPrompt("Probe: one more prompt.")
        writer.apply(.agentMessage("Probe: one more reply."))
        writer.endTurn()
        tick()
        try? await Task.sleep(for: .seconds(1))
        let after = sessions.chats[tab.id]?.items.count ?? 0
        check("a new item reached the live window", after != before, "\(before) → \(after) items")
        check("the reader stays put when a new item lands", abs(y - held) <= 2,
              "y \(f(held)) → \(f(y)), bottom \(f(bottomY))")

        // Paging: from just outside the threshold, one step to just inside it (top < 60), so the
        // offset paging records is where the reader stopped; then wait for the older page.
        await move(to: 200)
        try? await Task.sleep(for: .milliseconds(300))
        clip.scroll(to: clip.constrainBoundsRect(NSRect(origin: NSPoint(x: 0, y: 40), size: clip.bounds.size)).origin)
        scroll.reflectScrolledClipView(clip)
        let stopY = y, stopHeight = docHeight
        // A page is far taller than any row a load shows or hides (a spinner row is 34 pt), so wait
        // for a growth over 100 pt that then holds for half a second: the restore has landed.
        var waited = 0, steady = 0, lastHeight = docHeight
        while waited < 80, steady < 5 {
            try? await Task.sleep(for: .milliseconds(100))
            waited += 1
            steady = docHeight - stopHeight > 100 && docHeight == lastHeight ? steady + 1 : 0
            lastHeight = docHeight
        }
        let grown = docHeight - stopHeight
        check("an older page loads near the top", grown > 100, "document \(f(stopHeight)) → \(f(docHeight)) pt")
        if grown > 100 {
            check("the reader stays in place as it loads", abs(y - (stopY + grown)) <= 2,
                  "y \(f(stopY)) + \(f(grown)) = \(f(stopY + grown)), now \(f(y))")
        }

        // Jump to latest, twice: the second after scrolling up by hand.
        for round in 1...2 {
            if round == 2 { await move(to: max(0, bottomY - 2000)) }
            try? await Task.sleep(for: .milliseconds(1500))   // the button shows once off the bottom
            let pressed = await pressJump()
            try? await Task.sleep(for: .milliseconds(1500))
            check("Jump to latest #\(round) lands at the bottom", pressed != nil && abs(y - bottomY) <= 2,
                  "pressed \(pressed ?? "nothing (button not found)"), y \(f(y)), bottom \(f(bottomY))")
        }

        // The composer's text view (the window's one editable, non-field-editor text view), typed
        // into as the keyboard would, so its binding and height follow.
        func composer() -> NSTextView? {
            var stack: [NSView] = window.contentView.map { [$0] } ?? []
            while let view = stack.popLast() {
                if let text = view as? NSTextView, text.isEditable, !text.isFieldEditor { return text }
                stack.append(contentsOf: view.subviews)
            }
            return nil
        }
        func typeIntoComposer(_ string: String) {
            guard let text = composer() else { return }
            text.insertText(string, replacementRange: NSRange(location: 0, length: (text.string as NSString).length))
        }
        let viewport = { scroll.contentView.bounds.height }
        if composer() == nil {
            check("the composer's text view is found", false, "no editable NSTextView in the window")
        } else {
            let draft = (1...7).map { "probe line \($0)" }.joined(separator: "\n")
            for scrolledUp in [false, true] {
                let place = scrolledUp ? "scrolled up" : "at the bottom"
                if scrolledUp { await move(to: max(0, bottomY - 2000)) }
                try? await Task.sleep(for: .milliseconds(800))
                let before = y, short = viewport()
                typeIntoComposer(draft)
                try? await Task.sleep(for: .milliseconds(1000))
                let tall = viewport()
                if scrolledUp {
                    check("a taller composer leaves a reader \(place) in place", abs(y - before) <= 2,
                          "viewport \(f(short)) → \(f(tall)), y \(f(before)) → \(f(y))")
                } else {
                    check("a taller composer keeps a reader \(place) there", tall < short && abs(y - bottomY) <= 2,
                          "viewport \(f(short)) → \(f(tall)), y \(f(y)), bottom \(f(bottomY))")
                }
                let held = y
                typeIntoComposer("")
                try? await Task.sleep(for: .milliseconds(1000))
                if scrolledUp {
                    check("the composer shrinking leaves a reader \(place) in place", abs(y - held) <= 2,
                          "viewport \(f(tall)) → \(f(viewport())), y \(f(held)) → \(f(y))")
                } else {
                    check("the composer shrinking keeps a reader \(place) there", abs(y - bottomY) <= 2,
                          "viewport \(f(tall)) → \(f(viewport())), y \(f(y)), bottom \(f(bottomY))")
                }
            }
        }
        // Tables and code blocks scroll sideways on an overlay scroller whatever the system's
        // style (`overlayHorizontalScroller`); the chat's own scroll view keeps the system's.
        func descendants(_ root: NSView) -> [NSView] {
            var out: [NSView] = [], stack = root.subviews
            while let view = stack.popLast() { out.append(view); stack.append(contentsOf: view.subviews) }
            return out
        }
        let nested = (scroll.documentView.map(descendants) ?? []).compactMap { $0 as? NSScrollView }
            .filter { inner in descendants(inner).contains { $0 is OverlayScrollerView } }
        let legacyOnes = nested.filter { $0.scrollerStyle != .overlay || !$0.hasHorizontalScroller }
        check("tables and code blocks have an overlay horizontal scroller", !nested.isEmpty && legacyOnes.isEmpty,
              "\(nested.count) found, \(legacyOnes.count) not overlay; system style "
                  + (NSScroller.preferredScrollerStyle == .legacy ? "legacy" : "overlay"))
        check("the chat's own scroll view keeps the system's style",
              scroll.scrollerStyle == NSScroller.preferredScrollerStyle,
              scroll.scrollerStyle == .overlay ? "overlay" : "legacy")
        // A capture mid-scroll: the first that overflows, scrolled halfway, its scroller flashed.
        if let wide = nested.first(where: { ($0.documentView?.frame.width ?? 0) > $0.contentView.bounds.width + 20 }),
           let doc = wide.documentView {
            let clip = wide.contentView
            clip.scroll(to: NSPoint(x: (doc.frame.width - clip.bounds.width) / 2, y: clip.bounds.origin.y))
            wide.reflectScrolledClipView(clip)
            wide.flashScrollers()
            try? await Task.sleep(for: .milliseconds(150))
            if let rep = wide.bitmapImageRepForCachingDisplay(in: wide.bounds) {
                wide.cacheDisplay(in: wide.bounds, to: rep)
                try? rep.representation(using: .png, properties: [:])?
                    .write(to: URL(fileURLWithPath: dir + "/overlay-scroller.png"))
                lines.append("info  overlay-scroller.png: a wide block scrolled halfway, its scroller flashed")
            }
        }
        return lines
    }

    /// The sidebar's busy avatar at both sizes and the Working capsule, as the app draws them.
    private static func ringSample(_ tab: AgentSession) -> some View {
        HStack(spacing: 22) {
            Avatar(session: tab, size: SidebarMetrics.icon)
                .overlay { CometRing(size: SidebarMetrics.icon + 7) }
            Avatar(session: tab, size: SidebarMetrics.miniIcon)
                .overlay { CometRing(size: SidebarMetrics.miniIcon + 5) }
            WorkingCapsule(elapsed: "1m") {
                Text("Working…").font(.system(size: 13)).foregroundStyle(Theme.secondaryText)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 20)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Theme.surface)
    }

    /// The chat's scroll view: the tallest scroll view right of the sidebar whose content
    /// overflows it.
    private static func chatScrollView(in window: NSWindow) -> NSScrollView? {
        var stack: [NSView] = window.contentView.map { [$0] } ?? []
        var best: NSScrollView?
        while let view = stack.popLast() {
            stack.append(contentsOf: view.subviews)
            guard let scroll = view as? NSScrollView, let doc = scroll.documentView else { continue }
            let frame = scroll.convert(scroll.bounds, to: nil)
            guard frame.minX > 120, frame.height > 300, doc.frame.height > scroll.contentSize.height else { continue }
            if best.map({ frame.height > $0.frame.height }) ?? true { best = scroll }
        }
        return best
    }

    /// One steady scroll, per display frame, toward the top (`up`) or the bottom, for `seconds`
    /// or until that end stays reached for a second (paging found nothing older).
    private static func scrollPass(
        _ scroll: NSScrollView, up: Bool, seconds: Double, speed: Double
    ) async -> PassResult {
        let clip = scroll.contentView
        let flipped = scroll.documentView?.isFlipped ?? true
        var result = PassResult()
        result.docHeightStart = Double(scroll.documentView?.frame.height ?? 0)
        let bodyStart = PerfCounters.chatBody, plansStart = PerfCounters.statusBarPlans
        let cpuStart = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
        var start: CFTimeInterval?
        var last: CFTimeInterval?
        var atEndSince: CFTimeInterval?
        let driver = FrameDriver()
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            driver.onFrame = { link in
                let now = link.timestamp
                if start == nil { start = now }
                if let last {
                    result.intervals.append((now - last) * 1000)
                    result.vsync = link.targetTimestamp - link.timestamp
                }
                let dt = min(last.map { now - $0 } ?? (1.0 / 60), 0.1)
                last = now
                // Toward the top is a smaller y in a flipped document, a larger one otherwise.
                let towardTop = up == flipped ? -1.0 : 1.0
                let before = clip.bounds.origin
                var target = before
                target.y += towardTop * speed * dt
                let constrained = clip.constrainBoundsRect(NSRect(origin: target, size: clip.bounds.size)).origin
                clip.scroll(to: constrained)
                scroll.reflectScrolledClipView(clip)
                result.scrolled += abs(constrained.y - before.y)
                if abs(constrained.y - before.y) < 0.5 {
                    if atEndSince == nil { atEndSince = now }
                } else {
                    atEndSince = nil
                }
                let reachedEnd = atEndSince.map { now - $0 > 1 } ?? false
                if reachedEnd { result.reachedEnd = true }
                if now - (start ?? now) >= seconds || reachedEnd {
                    link.invalidate()
                    done.resume()
                }
            }
            let link = scroll.displayLink(target: driver, selector: #selector(FrameDriver.tick(_:)))
            link.add(to: .main, forMode: .common)
        }
        withExtendedLifetime(driver) {}
        result.mainCPU = Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - cpuStart) / 1_000_000
        result.wall = ((last ?? 0) - (start ?? 0)) * 1000
        result.chatBody = PerfCounters.chatBody - bodyStart
        result.statusBarPlans = PerfCounters.statusBarPlans - plansStart
        result.docHeightEnd = Double(scroll.documentView?.frame.height ?? 0)
        return result
    }
}

/// The display link's target: hands each frame to `onFrame` (on the main thread).
private final class FrameDriver: NSObject {
    var onFrame: (CADisplayLink) -> Void = { _ in }
    @objc func tick(_ link: CADisplayLink) { onFrame(link) }
}

/// One pass's (or a scenario's merged) numbers.
private struct PassResult {
    var intervals: [Double] = []
    var vsync: Double = 0
    var mainCPU: Double = 0
    var wall: Double = 0
    var chatBody = 0
    var statusBarPlans = 0
    var scrolled: Double = 0
    var docHeightStart: Double = 0
    var docHeightEnd: Double = 0
    var reachedEnd = false

    mutating func merge(_ other: PassResult) {
        intervals += other.intervals
        vsync = max(vsync, other.vsync)
        mainCPU += other.mainCPU
        wall += other.wall
        chatBody += other.chatBody
        statusBarPlans += other.statusBarPlans
        scrolled += other.scrolled
    }

    private func percentile(_ p: Double) -> Double {
        guard !intervals.isEmpty else { return 0 }
        let sorted = intervals.sorted()
        return sorted[min(sorted.count - 1, Int((Double(sorted.count - 1) * p).rounded()))]
    }

    private func share(over ms: Double) -> Double {
        intervals.isEmpty ? 0 : Double(intervals.filter { $0 > ms }.count) * 100 / Double(intervals.count)
    }

    private static func round(_ x: Double) -> Double { (x * 10).rounded() / 10 }

    func json(name: String) -> [String: Any] {
        [
            "name": name, "frames": intervals.count, "over16_7Pct": Self.round(share(over: 16.7)),
            "over33Pct": Self.round(share(over: 33.4)), "p50Ms": Self.round(percentile(0.5)),
            "p95Ms": Self.round(percentile(0.95)), "p99Ms": Self.round(percentile(0.99)),
            "maxMs": Self.round(intervals.max() ?? 0), "vsyncMs": Self.round(vsync * 1000),
            "mainCPUMs": Self.round(mainCPU), "wallMs": Self.round(wall),
            "mainCPUPct": wall > 0 ? Self.round(mainCPU * 100 / wall) : 0,
            "chatBodyEvaluations": chatBody, "statusBarPlans": statusBarPlans,
            "scrolledPt": Int(scrolled), "docHeightStart": Int(docHeightStart), "docHeightEnd": Int(docHeightEnd),
            "reachedEnd": reachedEnd, "droppedPct": Self.round(share(over: vsync * 1000 * 1.5)),
            "intervalsMs": intervals.map(Self.round),
        ]
    }

    func line(_ name: String) -> String {
        func f(_ x: Double) -> String { String(format: "%6.1f", x) }
        return name.padding(toLength: 8, withPad: " ", startingAt: 0)
            + String(format: "%7d", intervals.count) + "  " + f(share(over: 16.7)) + "%  " + f(share(over: 33.4)) + "% "
            + f(percentile(0.5)) + " " + f(percentile(0.95)) + " " + f(percentile(0.99)) + " "
            + f(intervals.max() ?? 0) + "  " + String(format: "%5.0f%%", wall > 0 ? mainCPU * 100 / wall : 0)
            + String(format: "%9d %9d", chatBody, statusBarPlans)
            + "  " + f(share(over: vsync * 1000 * 1.5)) + "%"
            + "   (vsync \(String(format: "%.1f", vsync * 1000)) ms)"
    }
}
