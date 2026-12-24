import AppKit
import Combine
import QuartzCore
import SwiftUI
import AdmiralCore

/// Probe-only counters, bumped from the views a scroll pass exercises. A plain increment: cheap
/// enough to leave in, and read only by `-probeChatScroll`.
enum PerfCounters {
    nonisolated(unsafe) static var chatBody = 0
    nonisolated(unsafe) static var statusBarPlans = 0
    /// Reply and prompt row bodies run (a hover flip used to re-run one).
    nonisolated(unsafe) static var rowBodies = 0
    /// Overlay-scroller set-ups run (`OverlayScrollerView`), and hover flags made (`HoverFlag`).
    nonisolated(unsafe) static var overlayConfigures = 0
    nonisolated(unsafe) static var hoverFlags = 0
    /// The fan-out of one change: publishes of the session manager and of the app model, chat item
    /// row bodies (`ChatItemView`) and sidebar tab row bodies (`SessionRow`) run.
    nonisolated(unsafe) static var managerPublishes = 0
    nonisolated(unsafe) static var modelPublishes = 0
    nonisolated(unsafe) static var chatItemBodies = 0
    nonisolated(unsafe) static var sidebarRowBodies = 0
    /// The seam: older pages loaded, paged-in history dropped, rows measured for the first time,
    /// and moves of the drawn-row window.
    nonisolated(unsafe) static var pageLoads = 0
    nonisolated(unsafe) static var historyDrops = 0
    nonisolated(unsafe) static var firstMeasures = 0
    nonisolated(unsafe) static var windowMoves = 0
    /// The Chat table (`ChatList`): cells made and reused, rows measured offscreen, and passes that
    /// noted changed row heights to the table.
    nonisolated(unsafe) static var tableRowsCreated = 0
    nonisolated(unsafe) static var tableRowsReused = 0
    nonisolated(unsafe) static var tableRowsMeasured = 0
    nonisolated(unsafe) static var tableHeightNotes = 0
    /// Layouts of the table's cell hosting views; scroll gestures the chat's scroll view began (a
    /// live scroll: only wheel-driven passes make them); bodies of the composer's option chips.
    nonisolated(unsafe) static var tableCellLayouts = 0
    nonisolated(unsafe) static var liveScrolls = 0
    nonisolated(unsafe) static var optionChips = 0
    /// Layouts of the window's root hosting view (`countRootLayouts`), fitting-size asks of the chat's
    /// scroll view, and publishes by source ("manager.sessions", "manager.chats", …, "model").
    nonisolated(unsafe) static var rootLayouts = 0
    nonisolated(unsafe) static var chatFittingSizes = 0
    nonisolated(unsafe) static var publishes: [String: Int] = [:]
    /// The model's forwarding throttle (`AppModel.managerForward`), read at the start and end of a pass.
    nonisolated(unsafe) static var forwardSent: () -> Int = { 0 }
    nonisolated(unsafe) static var forwardFolded: () -> Int = { 0 }
    /// The row the Chat table last put the reader back on, and where (`ChatListController.keepingPlace`).
    nonisolated(unsafe) static var lastAnchor = ""
    /// The last prepend restore: the content height it measured before and after the page.
    nonisolated(unsafe) static var lastRestore: (before: CGFloat, after: CGFloat)?

    @discardableResult static func countChatBody() -> Bool { chatBody += 1; return true }
    @discardableResult static func countOptionChips() -> Bool { optionChips += 1; return true }
    @discardableResult static func countRowBody() -> Bool { rowBodies += 1; return true }
    @discardableResult static func countChatItemBody() -> Bool { chatItemBodies += 1; return true }
    @discardableResult static func countSidebarRowBody() -> Bool { sidebarRowBodies += 1; return true }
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
                // The composer's option chips, as a real agent's tab has them (their menus were a
                // fifth of the main thread in a real app, and a probe tab without them never showed it).
                tab.acpConfigOptions = Self.probeTabOptions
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
            // Every publish counted, for the fan-out columns.
            let publishCounters = [
                sessions.objectWillChange.sink { PerfCounters.managerPublishes += 1 },
                objectWillChange.sink { PerfCounters.modelPublishes += 1 },
            ] + publishSources().map { name, publisher in
                publisher.sink { PerfCounters.publishes[name, default: 0] += 1 }
            }
            if let root = window.contentView { Self.countRootLayouts(of: root) }
            PerfCounters.forwardSent = { [weak self] in self?.managerForward.sent ?? 0 }
            PerfCounters.forwardFolded = { [weak self] in self?.managerForward.folded ?? 0 }
            var everKey = true
            var busyTab: AgentSession?
            var busyScroll: NSScrollView?
            var assertedOn = ""
            let peerSid = UUID().uuidString.lowercased()

            // Settings → Chat "Show tool calls in the conversation", both ways unless
            // ADMIRAL_SCROLL_TOOLCALLS says "on" or "off": tool calls are most of a long ACP
            // conversation, and off folds each run into one row. The asserting phase runs on the
            // last busy scenario — folded when both run, the setting users who fold have.
            let toolCalls: [Bool] = switch env["ADMIRAL_SCROLL_TOOLCALLS"] {
            case "on": [true]
            case "off": [false]
            default: [true, false]
            }
            let savedShowToolCalls = showToolCallsInChat
            let runs = ["idle", "busy"].flatMap { scenario in toolCalls.map { (scenario, $0) } }
            /// The up and down passes on `scroll`, recorded as `scenario`.
            func measure(_ scenario: String, scroll: NSScrollView, key: Bool) async {
                var passes: [[String: Any]] = []
                var all = PassResult()
                for direction in ["up", "down"] {
                    let result = await Self.scrollPass(scroll, up: direction == "up", seconds: 10, speed: 1500)
                    passes.append(result.json(name: direction))
                    all.merge(result)
                    try? await Task.sleep(for: .milliseconds(500))
                }
                record(scenario, all: all, passes: passes, key: key)
            }

            /// One scenario's numbers into the report.
            func record(_ scenario: String, all: PassResult, passes: [[String: Any]], key: Bool) {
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
                        + "→\(pass["docHeightEnd"] ?? 0) pt  reachedEnd \(pass["reachedEnd"] ?? false)"
                        + "  overlayConfigures \(pass["overlayConfigures"] ?? 0)"
                        + "  hoverFlags \(pass["hoverFlags"] ?? 0)")
                    summary.append("      fan-out per s: manager \(pass["managerPublishesPerS"] ?? 0)"
                        + "  model \(pass["modelPublishesPerS"] ?? 0)  chatBody \(pass["chatBodyPerS"] ?? 0)"
                        + "  chatItems \(pass["chatItemBodiesPerS"] ?? 0)"
                        + "  sidebarRows \(pass["sidebarRowBodiesPerS"] ?? 0)"
                        + "  barPlans \(pass["statusBarPlansPerS"] ?? 0)")
                    summary.append("      seam: page loads \(pass["pageLoads"] ?? 0)"
                        + "  history drops \(pass["historyDrops"] ?? 0)"
                        + "  first measures \(pass["firstMeasures"] ?? 0)  window moves \(pass["windowMoves"] ?? 0)")
                    summary.append("      table: rows created \(pass["tableRowsCreated"] ?? 0)"
                        + "  reused \(pass["tableRowsReused"] ?? 0)  measured \(pass["tableRowsMeasured"] ?? 0)"
                        + "  height notes \(pass["tableHeightNotes"] ?? 0)"
                        + "  cell layouts \(pass["tableCellLayoutsPerS"] ?? 0)/s"
                        + "  live scrolls \(pass["liveScrolls"] ?? 0)  option chips \(pass["optionChipsPerS"] ?? 0)/s")
                    let perSource = (pass["publishesPerS"] as? [String: Double] ?? [:])
                        .sorted { $0.value > $1.value }.map { "\($0.key) \($0.value)" }.joined(separator: "  ")
                    summary.append("      root: layouts \(pass["rootLayoutsPerS"] ?? 0)/s"
                        + "  chat fitting sizes \(pass["chatFittingSizes"] ?? 0)  publishes/s: \(perSource)")
                }
            }

            // ADMIRAL_SCROLL_ONLY=assert: the asserting phase alone (about a minute), on the scenario
            // it asserts on — no measured passes, no realistic or seam scenarios.
            // ADMIRAL_SCROLL_ONLY=wheel: the realistic scenarios alone (24 tabs, two streaming), driven by
            // synthetic trackpad events (`ADMIRAL_SCROLL_DRIVE=wheel` drives any run that way), no asserts.
            let assertOnly = env["ADMIRAL_SCROLL_ONLY"] == "assert"
            let wheelOnly = env["ADMIRAL_SCROLL_ONLY"] == "wheel"
            Self.wheelDriven = wheelOnly || env["ADMIRAL_SCROLL_DRIVE"] == "wheel"
            notes.append("driven by " + (Self.wheelDriven ? "synthetic scroll-wheel events (phases + momentum)"
                                                          : "per-frame clip view moves"))
            let assertedRun = runs.lastIndex { $0.0 == "busy" }
            for (n, (base, show)) in runs.enumerated() where !wheelOnly && (!assertOnly || n == assertedRun) {
                let busy = base == "busy"
                let scenario = "\(base)/\(show ? "shown" : "folded")"
                showToolCallsInChat = show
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
                if busy { busyTab = main; busyScroll = scroll; assertedOn = scenario }
                notes.append("\(scenario): scroll view \(type(of: scroll)), document "
                    + "\(type(of: scroll.documentView as Any)), flipped \(scroll.documentView?.isFlipped ?? false)")

                if !assertOnly { await measure(scenario, scroll: scroll, key: key) }
            }

            /// The realistic scenarios (`ChatScrollProbe+Realistic.swift`): 24 tabs, two others
            /// working, the tick running — then the scrolled tab working too. Folded, as the users
            /// who reported the stutter have it. They replace every tab, and the second appends to
            /// the fixture's copy.
            @MainActor func runRealistic(suffix: String) async {
                showToolCallsInChat = false
                for selfStreaming in [false, true] {
                    let scenario = (selfStreaming ? "real/self" : "real/others") + suffix
                    let seeded = seedRealisticTabs(mainSid: sid, selfStreaming: selfStreaming)
                    let streams = startProbeStreams(seeded.streamers)
                    try? await Task.sleep(for: .seconds(3))   // the live window reads; the streams warm up
                    if !(NSApp.isActive && window.isKeyWindow) {
                        NSApp.activate()
                        window.makeKeyAndOrderFront(nil)
                        try? await Task.sleep(for: .seconds(1))
                    }
                    let key = NSApp.isActive && window.isKeyWindow && window.occlusionState.contains(.visible)
                    everKey = everKey && key
                    if let scroll = Self.chatScrollView(in: window) {
                        notes.append("\(scenario): \(sessions.sessions.count) tabs, "
                            + "\(seeded.streamers.count) streaming, tick running")
                        await measure(scenario, scroll: scroll, key: key)
                    } else {
                        notes.append("\(scenario): no chat NSScrollView found — not measured")
                    }
                    streams.stop()
                }
            }

            /// The page seam (`seam/…`), as the user who reported the lag scrolls: in the realistic
            /// window, up until an older page loads, then back and forth across that seam a screen
            /// and a half each way, down to the bottom and a stay there long enough for the history
            /// to be dropped, then up past the seam again. Each phase measured on its own.
            @MainActor func runSeam(suffix: String) async {
                showToolCallsInChat = false
                let seeded = seedRealisticTabs(mainSid: sid, selfStreaming: false)
                let streams = startProbeStreams(seeded.streamers)
                defer { streams.stop() }
                try? await Task.sleep(for: .seconds(3))
                if !(NSApp.isActive && window.isKeyWindow) {
                    NSApp.activate()
                    window.makeKeyAndOrderFront(nil)
                    try? await Task.sleep(for: .seconds(1))
                }
                let key = NSApp.isActive && window.isKeyWindow && window.occlusionState.contains(.visible)
                everKey = everKey && key
                guard let scroll = Self.chatScrollView(in: window) else {
                    notes.append("seam\(suffix): no chat NSScrollView found — not measured")
                    return
                }
                func phase(_ name: String, _ steps: [(up: Bool, seconds: Double)],
                           until: (() -> Bool)? = nil) async {
                    var all = PassResult()
                    var passes: [[String: Any]] = []
                    for (n, step) in steps.enumerated() {
                        let result = await Self.scrollPass(scroll, up: step.up, seconds: step.seconds, speed: 1500,
                                                           until: until)
                        passes.append(result.json(name: "\(step.up ? "up" : "down")\(n + 1)"))
                        all.merge(result)
                    }
                    record("seam/\(name)\(suffix)", all: all, passes: passes, key: key)
                }
                let loads = PerfCounters.pageLoads
                await phase("to-seam", [(true, 30)], until: { PerfCounters.pageLoads > loads })
                try? await Task.sleep(for: .milliseconds(500))
                await phase("oscillate", Array(repeating: [(false, 1.0), (true, 1.0)], count: 4).flatMap { $0 })
                await phase("down", [(false, 30)])
                // At the bottom long enough for the paged-in history to go (15 s), then back up.
                let drops = PerfCounters.historyDrops
                try? await Task.sleep(for: .seconds(17))
                notes.append("seam\(suffix): history dropped at the bottom: \(PerfCounters.historyDrops > drops)")
                await phase("return", [(true, 6)])
            }

            // Realistic, before anything has walked the accessibility tree (the asserting phase
            // does). Then the busy scenario is set up again for the assertions.
            let realistic = env["ADMIRAL_SCROLL_REALISTIC"] != "off" && !assertOnly && !wheelOnly
            if wheelOnly { await runRealistic(suffix: "") }
            if realistic, let asserted = runs.last(where: { $0.0 == "busy" }) {
                await runRealistic(suffix: "")
                if env["ADMIRAL_SCROLL_SEAM"] != "off" { await runSeam(suffix: "") }
                showToolCallsInChat = asserted.1
                for old in sessions.sessions { sessions.delete(old.id) }
                let peer = tab("busy-peer", sid: peerSid, status: .busy, color: "#3FB68B")
                let main = tab("scroll-me", sid: sid, status: .busy, color: "#4C8DFF")
                sessions.register(peer, handle: nil)
                sessions.register(main, handle: nil)
                sessions.refreshChat(main.id)
                selectTerminal(main.id)
                try? await Task.sleep(for: .seconds(2.5))
                busyTab = main
                busyScroll = Self.chatScrollView(in: window)
            }

            // Asserted, still in the busy scenario: the reader's place holds through ticks and a new
            // item, paging keeps it, and Jump to latest lands at the bottom (twice).
            var checks: [String] = []
            if wheelOnly {
                checks = ["info  asserting phase skipped (ADMIRAL_SCROLL_ONLY=wheel)"]
            } else if let tab = busyTab, let scroll = busyScroll {
                checks = ["info  asserted on \(assertedOn)"]
                    + (await assertScrolling(tab: tab, scroll: scroll, window: window, mirror: mirror, sid: sid,
                                           dir: dir))
                everKey = everKey && NSApp.isActive && window.isKeyWindow
            } else {
                checks = ["FAIL  asserting phase — no busy tab / scroll view"]
            }
            let failed = checks.contains { $0.hasPrefix("FAIL") }

            // The same, once the accessibility tree is live: the asserting phase walked it (Jump to
            // latest is pressed through it), and SwiftUI then keeps every text's accessible form
            // current on each update — as it does for any user with an accessibility client running
            // (a window manager, a launcher, Voice Control). Scenarios suffixed "+ax".
            if realistic { await runRealistic(suffix: "+ax") }   // never in a fast mode
            if realistic, env["ADMIRAL_SCROLL_SEAM"] != "off" {
                await runSeam(suffix: "+ax")
            }
            showToolCallsInChat = savedShowToolCalls
            publishCounters.forEach { $0.cancel() }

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
                + "scenario       frames  >16.7ms  >33ms   p50    p95    p99    max   mainCPU  chatBody  barPlans"
                + "  rowBodies  dropped"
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

        PerfCounters.lastRestore = nil
        // Paging: from just outside the threshold, one step to just inside it (top < 60), so the
        // offset paging records is where the reader stopped; then wait for the older page.
        await move(to: 200)
        try? await Task.sleep(for: .milliseconds(300))
        clip.scroll(to: clip.constrainBoundsRect(NSRect(origin: NSPoint(x: 0, y: 40), size: clip.bounds.size)).origin)
        scroll.reflectScrolledClipView(clip)
        let stopY = y, stopHeight = docHeight
        // What the reader is looking at: the drawn text nearest the viewport's middle, and where it is
        // on screen. A load must leave that text where it was (compared, never printed: the fixture
        // is real content).
        let watched = Self.watchedText(in: scroll)
        // And the table's row nearest the viewport's middle, by id, with its top's distance from the
        // viewport's top (`ChatListController.probeRows`): the unambiguous form of the same check.
        let watchedRow = ChatListController.probeCurrent?.probeRowNearMiddle()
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
        // What the app's restore measured, against what the probe saw once things settled: growth
        // after the restore (rows of the new page changing height late) moves the reader by
        // exactly that much, and says where to look.
        if let restore = PerfCounters.lastRestore {
            lines.append("info  restore measured \(f(restore.before)) → \(f(restore.after)) pt "
                + "(page \(f(restore.after - restore.before))); the document then changed "
                + "\(f(docHeight - restore.after)) pt more after it; probe saw \(f(stopHeight)) → \(f(docHeight))")
        }
        check("an older page loads near the top", grown > 100, "document \(f(stopHeight)) → \(f(docHeight)) pt")
        if grown > 100 {
            // The table measures rows a few at a time after a load, the ones below the reader too, and
            // those change the document's height without moving the reader: there the old position
            // plus the growth is not where they should be. What must hold is that what they were
            // reading stays put on screen; the arithmetic is kept as the contract of the SwiftUI
            // column (ADMIRAL_CHAT_TABLE=off), which measures every row before the restore.
            let table = scroll.documentView is NSTableView
            let arithmetic = abs(y - (stopY + grown)) <= 2
            let detail = "y \(f(stopY)) + \(f(grown)) = \(f(stopY + grown)), now \(f(y))"
            if table {
                let off = arithmetic ? "holds" : "off by \(f(y - stopY - grown)) pt"
                lines.append("info  position arithmetic \(off) — " + detail
                    + "; restored on \(PerfCounters.lastAnchor)")
                if let watchedRow, let now = ChatListController.probeCurrent?.probeScreenTop(of: watchedRow.id) {
                    check("the reader stays in place as it loads", abs(now - watchedRow.screenTop) <= 2,
                          "\(watchedRow.id) (nearest the middle before the load) top at "
                              + "\(f(watchedRow.screenTop)) → \(f(now)) pt from the viewport's top")
                } else {
                    check("the reader stays in place as it loads", false,
                          watchedRow == nil ? "no table row in view before the load"
                              : "\(watchedRow?.id ?? "") is no longer in the table (\(detail))")
                }
                if let watched, let now = Self.watchedText(in: scroll, matching: watched.text, near: watched.screenY) {
                    let below = (docHeight - now.docY) - (stopHeight - watched.docY)
                    lines.append("info  the text nearest the middle (\(watched.text.count) chars) at window y "
                        + "\(f(watched.screenY)) → \(f(now.screenY)); the document below it changed \(f(below)) pt")
                } else {
                    lines.append("info  the text nearest the middle: "
                        + (watched == nil ? "none found before the load" : "not found in view after it"))
                }
            } else {
                check("the reader stays in place as it loads", arithmetic, detail)
            }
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
        func nestedScrollViews() -> [NSScrollView] {
            (scroll.documentView.map(descendants) ?? []).compactMap { $0 as? NSScrollView }
                .filter { inner in descendants(inner).contains { $0 is OverlayScrollerView } }
        }
        var nested = nestedScrollViews()
        // The table has views only for the rows on screen: with no table or code block in view, page
        // up through the chat (a screen at a time) until one is.
        if nested.isEmpty {
            let step = clip.bounds.height * 0.9
            var target = y
            while nested.isEmpty, target > 0 {
                target = max(0, target - step)
                clip.scroll(to: clip.constrainBoundsRect(NSRect(origin: NSPoint(x: 0, y: target),
                                                                size: clip.bounds.size)).origin)
                scroll.reflectScrolledClipView(clip)
                try? await Task.sleep(for: .milliseconds(150))
                nested = nestedScrollViews()
            }
            lines.append("info  looked for a table or code block up to y \(f(y))")
        }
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

    /// A drawn text in the chat (`accessibilityRole` static text) nearest the viewport's middle, or the
    /// one equal to `text` nearest `near`: its text, its middle's y in the window (screen position,
    /// whatever the scroll offset) and in the document.
    private static func watchedText(in scroll: NSScrollView, matching text: String? = nil, near: CGFloat? = nil)
        -> (text: String, screenY: CGFloat, docY: CGFloat)? {
        guard let window = scroll.window, let doc = scroll.documentView else { return nil }
        let viewport = scroll.contentView.convert(scroll.contentView.bounds, to: nil)
        var found: [(String, CGFloat)] = []
        var stack: [Any] = [doc]
        var seen: Set<ObjectIdentifier> = []
        while let element = stack.popLast() {
            if let object = element as? AnyObject, !seen.insert(ObjectIdentifier(object)).inserted { continue }
            guard let node = element as? NSAccessibilityProtocol else { continue }
            let value = [node.accessibilityValue() as? String, node.accessibilityLabel()]
                .compactMap { $0 }.joined(separator: " ")
            if node.accessibilityRole() == .staticText, value.count >= 12 {
                let frame = window.convertFromScreen(node.accessibilityFrame())
                if frame.height > 0, frame.minY >= viewport.minY, frame.maxY <= viewport.maxY {
                    found.append((value, frame.midY))
                }
            }
            stack.append(contentsOf: node.accessibilityChildren() ?? [])
            if let view = element as? NSView { stack.append(contentsOf: view.subviews) }
        }
        let candidates = text.map { t in found.filter { $0.0 == t } } ?? found
        let target = near ?? viewport.midY
        guard let best = candidates.min(by: { abs($0.1 - target) < abs($1.1 - target) }) else { return nil }
        let docY = doc.convert(NSPoint(x: 0, y: best.1), from: nil).y
        return (best.0, best.1, docY)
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

    /// Every layout of the window's root hosting view counted (`PerfCounters.rootLayouts`): its class's
    /// `layout` is replaced, for this probe process only, by one that counts and calls the original.
    private static func countRootLayouts(of root: NSView) {
        guard !rootLayoutsCounted, let cls = object_getClass(root),
              let method = class_getInstanceMethod(cls, #selector(NSView.layout)) else { return }
        rootLayoutsCounted = true
        typealias Layout = @convention(c) (AnyObject, Selector) -> Void
        let original = unsafeBitCast(method_getImplementation(method), to: Layout.self)
        weak var counted = root
        let counting: @convention(block) (AnyObject) -> Void = { view in
            if view === counted { PerfCounters.rootLayouts += 1 }
            original(view, #selector(NSView.layout))
        }
        class_replaceMethod(cls, #selector(NSView.layout), imp_implementationWithBlock(counting),
                            method_getTypeEncoding(method))
    }
    nonisolated(unsafe) private static var rootLayoutsCounted = false

    /// The publishers a scroll's fan-out is attributed to: each of the session manager's published
    /// fields, and the model's forwarding throttle's sends.
    private func publishSources() -> [(String, AnyPublisher<Void, Never>)] {
        let m = sessions
        return [
            ("manager.sessions", m.$sessions.map { _ in () }.eraseToAnyPublisher()),
            ("manager.selectedID", m.$selectedID.map { _ in () }.eraseToAnyPublisher()),
            ("manager.conversations", m.$conversations.map { _ in () }.eraseToAnyPublisher()),
            ("manager.chats", m.$chats.map { _ in () }.eraseToAnyPublisher()),
            ("manager.agentUsage", m.$agentUsage.map { _ in () }.eraseToAnyPublisher()),
            ("manager.activity", m.$activity.map { _ in () }.eraseToAnyPublisher()),
            ("goals", goalsStore.objectWillChange.map { _ in () }.eraseToAnyPublisher()),
            ("usage", usage.objectWillChange.map { _ in () }.eraseToAnyPublisher()),
        ]
    }

    /// Wheel-driven passes (`ADMIRAL_SCROLL_DRIVE=wheel`, `ADMIRAL_SCROLL_ONLY=wheel`).
    nonisolated(unsafe) static var wheelDriven = false

    /// One synthetic trackpad scroll event over the chat, queued as the event thread would queue it:
    /// `phase` 1 began, 2 changed, 4 ended (0 none); `momentum` 1 begin, 2 continue, 3 end. Positive
    /// `delta` scrolls toward the top.
    private static func postWheel(_ scroll: NSScrollView, delta: Double, phase: Int64, momentum: Int64 = 0) {
        guard let window = scroll.window,
              let event = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1,
                                  wheel1: Int32(delta.rounded()), wheel2: 0, wheel3: 0) else { return }
        let middle = window.convertPoint(toScreen: scroll.convert(NSPoint(x: scroll.bounds.midX,
                                                                          y: scroll.bounds.midY), to: nil))
        let primaryHeight = NSScreen.screens.first?.frame.height ?? 0
        event.location = CGPoint(x: middle.x, y: primaryHeight - middle.y)   // CG: top-left origin
        event.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
        event.setIntegerValueField(.scrollWheelEventScrollPhase, value: phase)
        event.setIntegerValueField(.scrollWheelEventMomentumPhase, value: momentum)
        event.setDoubleValueField(.scrollWheelEventFixedPtDeltaAxis1, value: delta)
        event.setIntegerValueField(.scrollWheelEventPointDeltaAxis1, value: Int64(delta.rounded()))
        event.setIntegerValueField(.mouseEventWindowUnderMousePointer, value: Int64(window.windowNumber))
        event.setIntegerValueField(.mouseEventWindowUnderMousePointerThatCanHandleThisEvent,
                                   value: Int64(window.windowNumber))
        // Straight to the chat's scroll view: queued with `NSApp.postEvent`, AppKit dropped them
        // (0 pt scrolled, no live scroll).
        guard let ns = NSEvent(cgEvent: event) else { return }
        scroll.scrollWheel(with: ns)
    }

    /// One steady scroll, per display frame, toward the top (`up`) or the bottom, for `seconds`
    /// or until that end stays reached for a second (paging found nothing older).
    private static func scrollPass(
        _ scroll: NSScrollView, up: Bool, seconds: Double, speed: Double, until: (() -> Bool)? = nil
    ) async -> PassResult {
        let clip = scroll.contentView
        let flipped = scroll.documentView?.isFlipped ?? true
        var result = PassResult()
        result.docHeightStart = Double(scroll.documentView?.frame.height ?? 0)
        let bodyStart = PerfCounters.chatBody, plansStart = PerfCounters.statusBarPlans
        let rowsStart = PerfCounters.rowBodies
        let overlayStart = PerfCounters.overlayConfigures, flagsStart = PerfCounters.hoverFlags
        let managerStart = PerfCounters.managerPublishes, modelStart = PerfCounters.modelPublishes
        let itemsStart = PerfCounters.chatItemBodies, sidebarStart = PerfCounters.sidebarRowBodies
        let loadsStart = PerfCounters.pageLoads, dropsStart = PerfCounters.historyDrops
        let measuresStart = PerfCounters.firstMeasures, movesStart = PerfCounters.windowMoves
        let createdStart = PerfCounters.tableRowsCreated, reusedStart = PerfCounters.tableRowsReused
        let measuredStart = PerfCounters.tableRowsMeasured, notesStart = PerfCounters.tableHeightNotes
        let layoutsStart = PerfCounters.tableCellLayouts, liveStart = PerfCounters.liveScrolls
        let chipsStart = PerfCounters.optionChips
        let wheel = wheelDriven
        let rootStart = PerfCounters.rootLayouts, fittingStart = PerfCounters.chatFittingSizes
        PerfCounters.publishes["forward.sent"] = PerfCounters.forwardSent()
        PerfCounters.publishes["forward.folded"] = PerfCounters.forwardFolded()
        let publishesStart = PerfCounters.publishes
        var frames = 0
        var lastY = clip.bounds.origin.y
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
                frames += 1
                if wheel {
                    // A trackpad gesture: began, changed each frame for 80% of the pass, then momentum
                    // decaying to the end (the clip view moves as AppKit handles each event).
                    let elapsed = now - (start ?? now)
                    let delta = (up ? 1.0 : -1.0) * speed * dt
                    if elapsed < seconds * 0.8 {
                        postWheel(scroll, delta: delta, phase: frames == 1 ? 1 : 2)
                    } else {
                        if !result.momentum { postWheel(scroll, delta: 0, phase: 4) }
                        let left = max(0, 1 - (elapsed - seconds * 0.8) / (seconds * 0.2))
                        postWheel(scroll, delta: delta * left, phase: 0, momentum: result.momentum ? 2 : 1)
                        result.momentum = true
                    }
                } else {
                    // Toward the top is a smaller y in a flipped document, a larger one otherwise.
                    let towardTop = up == flipped ? -1.0 : 1.0
                    var target = clip.bounds.origin
                    target.y += towardTop * speed * dt
                    let constrained = clip.constrainBoundsRect(NSRect(origin: target, size: clip.bounds.size)).origin
                    clip.scroll(to: constrained)
                    scroll.reflectScrolledClipView(clip)
                }
                let y = clip.bounds.origin.y
                result.scrolled += abs(y - lastY)
                if abs(y - lastY) < 0.5, !wheel || frames > 10 {
                    if atEndSince == nil { atEndSince = now }
                } else {
                    atEndSince = nil
                }
                lastY = y
                let reachedEnd = atEndSince.map { now - $0 > 1 } ?? false
                if reachedEnd { result.reachedEnd = true }
                if now - (start ?? now) >= seconds || reachedEnd || until?() == true {
                    if wheel { postWheel(scroll, delta: 0, phase: 0, momentum: 3) }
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
        result.rowBodies = PerfCounters.rowBodies - rowsStart
        result.overlayConfigures = PerfCounters.overlayConfigures - overlayStart
        result.hoverFlags = PerfCounters.hoverFlags - flagsStart
        result.managerPublishes = PerfCounters.managerPublishes - managerStart
        result.modelPublishes = PerfCounters.modelPublishes - modelStart
        result.chatItemBodies = PerfCounters.chatItemBodies - itemsStart
        result.sidebarRowBodies = PerfCounters.sidebarRowBodies - sidebarStart
        result.pageLoads = PerfCounters.pageLoads - loadsStart
        result.historyDrops = PerfCounters.historyDrops - dropsStart
        result.firstMeasures = PerfCounters.firstMeasures - measuresStart
        result.windowMoves = PerfCounters.windowMoves - movesStart
        result.tableRowsCreated = PerfCounters.tableRowsCreated - createdStart
        result.tableRowsReused = PerfCounters.tableRowsReused - reusedStart
        result.tableRowsMeasured = PerfCounters.tableRowsMeasured - measuredStart
        result.tableHeightNotes = PerfCounters.tableHeightNotes - notesStart
        result.tableCellLayouts = PerfCounters.tableCellLayouts - layoutsStart
        result.liveScrolls = PerfCounters.liveScrolls - liveStart
        result.optionChips = PerfCounters.optionChips - chipsStart
        result.rootLayouts = PerfCounters.rootLayouts - rootStart
        PerfCounters.publishes["forward.sent"] = PerfCounters.forwardSent()
        PerfCounters.publishes["forward.folded"] = PerfCounters.forwardFolded()
        result.chatFittingSizes = PerfCounters.chatFittingSizes - fittingStart
        result.publishes = PerfCounters.publishes.mapValues { $0 }.reduce(into: [:]) { out, entry in
            let n = entry.value - (publishesStart[entry.key] ?? 0)
            if n > 0 { out[entry.key] = n }
        }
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
    var rowBodies = 0
    var overlayConfigures = 0
    var hoverFlags = 0
    var managerPublishes = 0
    var modelPublishes = 0
    var chatItemBodies = 0
    var sidebarRowBodies = 0
    var pageLoads = 0
    var historyDrops = 0
    var firstMeasures = 0
    var windowMoves = 0
    var tableRowsCreated = 0
    var tableRowsReused = 0
    var tableRowsMeasured = 0
    var tableHeightNotes = 0
    var tableCellLayouts = 0
    var liveScrolls = 0
    var optionChips = 0
    var rootLayouts = 0
    var chatFittingSizes = 0
    var publishes: [String: Int] = [:]
    /// A wheel-driven pass reached its momentum tail.
    var momentum = false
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
        rowBodies += other.rowBodies
        overlayConfigures += other.overlayConfigures
        hoverFlags += other.hoverFlags
        managerPublishes += other.managerPublishes
        modelPublishes += other.modelPublishes
        chatItemBodies += other.chatItemBodies
        sidebarRowBodies += other.sidebarRowBodies
        pageLoads += other.pageLoads
        historyDrops += other.historyDrops
        firstMeasures += other.firstMeasures
        windowMoves += other.windowMoves
        tableRowsCreated += other.tableRowsCreated
        tableRowsReused += other.tableRowsReused
        tableRowsMeasured += other.tableRowsMeasured
        tableHeightNotes += other.tableHeightNotes
        tableCellLayouts += other.tableCellLayouts
        liveScrolls += other.liveScrolls
        optionChips += other.optionChips
        rootLayouts += other.rootLayouts
        chatFittingSizes += other.chatFittingSizes
        publishes.merge(other.publishes, uniquingKeysWith: +)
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

    /// A count over the pass's wall time.
    private func perSecond(_ count: Int) -> Double { wall > 0 ? Self.round(Double(count) * 1000 / wall) : 0 }

    func json(name: String) -> [String: Any] {
        [
            "name": name, "frames": intervals.count, "over16_7Pct": Self.round(share(over: 16.7)),
            "over33Pct": Self.round(share(over: 33.4)), "p50Ms": Self.round(percentile(0.5)),
            "p95Ms": Self.round(percentile(0.95)), "p99Ms": Self.round(percentile(0.99)),
            "maxMs": Self.round(intervals.max() ?? 0), "vsyncMs": Self.round(vsync * 1000),
            "mainCPUMs": Self.round(mainCPU), "wallMs": Self.round(wall),
            "mainCPUPct": wall > 0 ? Self.round(mainCPU * 100 / wall) : 0,
            "chatBodyEvaluations": chatBody, "statusBarPlans": statusBarPlans, "rowBodies": rowBodies,
            "overlayConfigures": overlayConfigures, "hoverFlags": hoverFlags,
            "managerPublishes": managerPublishes, "modelPublishes": modelPublishes,
            "chatItemBodies": chatItemBodies, "sidebarRowBodies": sidebarRowBodies,
            "pageLoads": pageLoads, "historyDrops": historyDrops, "firstMeasures": firstMeasures,
            "windowMoves": windowMoves, "tableRowsCreated": tableRowsCreated, "tableRowsReused": tableRowsReused,
            "tableRowsMeasured": tableRowsMeasured, "tableHeightNotes": tableHeightNotes,
            "tableCellLayouts": tableCellLayouts, "tableCellLayoutsPerS": perSecond(tableCellLayouts),
            "liveScrolls": liveScrolls, "optionChips": optionChips, "optionChipsPerS": perSecond(optionChips),
            "rootLayouts": rootLayouts, "rootLayoutsPerS": perSecond(rootLayouts),
            "chatFittingSizes": chatFittingSizes,
            "publishesPerS": publishes.mapValues(perSecond),
            "managerPublishesPerS": perSecond(managerPublishes), "modelPublishesPerS": perSecond(modelPublishes),
            "chatBodyPerS": perSecond(chatBody), "chatItemBodiesPerS": perSecond(chatItemBodies),
            "sidebarRowBodiesPerS": perSecond(sidebarRowBodies), "statusBarPlansPerS": perSecond(statusBarPlans),
            "scrolledPt": Int(scrolled), "docHeightStart": Int(docHeightStart), "docHeightEnd": Int(docHeightEnd),
            "reachedEnd": reachedEnd, "droppedPct": Self.round(share(over: vsync * 1000 * 1.5)),
            "intervalsMs": intervals.map(Self.round),
        ]
    }

    func line(_ name: String) -> String {
        func f(_ x: Double) -> String { String(format: "%6.1f", x) }
        return name.padding(toLength: 13, withPad: " ", startingAt: 0)
            + String(format: "%7d", intervals.count) + "  " + f(share(over: 16.7)) + "%  " + f(share(over: 33.4)) + "% "
            + f(percentile(0.5)) + " " + f(percentile(0.95)) + " " + f(percentile(0.99)) + " "
            + f(intervals.max() ?? 0) + "  " + String(format: "%5.0f%%", wall > 0 ? mainCPU * 100 / wall : 0)
            + String(format: "%9d %9d %10d", chatBody, statusBarPlans, rowBodies)
            + "  " + f(share(over: vsync * 1000 * 1.5)) + "%"
            + "   (vsync \(String(format: "%.1f", vsync * 1000)) ms)"
    }
}
