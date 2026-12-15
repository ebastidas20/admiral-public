import AppKit
import SwiftUI
import AdmiralCore

/// The weekly-usage pills, for `-probeProfilesUI`: the real status bar drawn at each pace
/// level, unknown, an expired sign-in, and a login with no usage data (no pills); at every width
/// down to the narrowest the window allows, with a PR and a checklist, and the folded PR's
/// merge confirm opened and closed with Esc; then the app's own `UsageService`, its own 1 s
/// timer polling fixture logins (default on Max 20x and `team` on a Team plan, with different
/// usage; `personal` on Pro, whose answer has no week; `lapsed` on Max 20x, refused until its
/// first good read), and each tab drawn through the real `DetailView` — never the real
/// Keychain or the endpoint. Every case dark and light.
extension AppModel {
    final class HeightBox { var height: CGFloat? }
    /// The status bar's `confirmingMerge`, owned by the probe (the model's, in the app).
    final class MergeConfirm: ObservableObject { @Published var open = false }
    /// The real status bar with its merge confirm bound to `confirm`.
    struct MergeConfirmHost: View {
        @ObservedObject var confirm: MergeConfirm
        let session: AgentSession
        let conversation: Conversation
        let pr: PRStatus
        let usage: ProfileUsage?

        var body: some View {
            StatusBar(session: session, conversation: conversation, prStatus: pr,
                      confirmingMerge: $confirm.open, usage: usage)
        }
    }
    /// What the bar's `openURL` was asked to open, and how the press went.
    final class OpenedLink {
        var url: URL?
        var press = "not pressed"
    }

    typealias UsageDraw = (_ name: String, _ view: AnyView, _ size: NSSize, _ dark: Bool,
                           _ inspect: @escaping (NSView) -> Void) async -> Void

    /// What a drawn status bar must show. `pace` is "<lit> of 5 · <label>" and `percent` the
    /// percent pill's text; nil = that pill not drawn at all.
    struct BarExpectation {
        var pace: String?
        var percent: String?
        /// The pace pill without its words (true), with them (false); nil = either.
        var compact: Bool? = nil
        /// The PR folded to its `PR #n` chip (true) or with its status chips (false); nil = either.
        var prFolded: Bool? = nil
        /// The tooltips the pills must carry (`ProfileUsage.paceHelp`/`percentHelp`), and words
        /// each must contain (the profile, the account).
        var paceHelp: String? = nil
        var percentHelp: String? = nil
        var helpNames: [String] = []
        /// Left chips (by role) that must be drawn whole, and ones that must keep their comfortable width.
        var whole: [String] = []
        var comfortable: [String] = []
    }

    /// Checks one drawn bar against `e`. `room` is the width its row was given.
    func checkBar(_ name: String, _ rec: StatusBarRecorder, height: CGFloat?, room: CGFloat,
                  _ e: BarExpectation, check: (String, Bool, String) -> Void) {
        check("\(name): pace pill", rec.pace == e.pace, rec.pace ?? "not drawn")
        if let pace = e.pace, let lit = Int(pace.prefix(1)) {
            check("\(name): \(lit) of 5 chevrons drawn lit", rec.chevrons.count == 5 && rec.litChevrons == lit,
                  "\(rec.litChevrons) lit of \(rec.chevrons.count) drawn")
        }
        check("\(name): percent pill", rec.percent == e.percent, rec.percent ?? "not drawn")
        // One line, always, and nothing drawn past the bar's edge.
        check("\(name): one line", (height ?? 99) <= 41, "\(height ?? 0) pt")
        check("\(name): fits its width", (rec.needed ?? .infinity) <= room + 0.5,
              "needs \(Int(rec.needed ?? -1)) of \(Int(room)) pt")
        if let compact = e.compact {
            check("\(name): pace words \(compact ? "dropped" : "shown")", rec.paceCompact == compact,
                  rec.paceCompact.map { $0 ? "compact" : "full" } ?? "not drawn")
        }
        if let folded = e.prFolded {
            check("\(name): PR \(folded ? "folded to PR #n" : "with its status chips")", rec.step?.prFolded == folded,
                  rec.step.map { "\($0)" } ?? "no right end")
        }
        if let help = e.paceHelp {
            check("\(name): pace tooltip", rec.paceHelp == help, rec.paceHelp ?? "none")
        }
        // Chevrons alone: the level's words are in the tooltip.
        if rec.paceCompact == true, let pace = rec.pace, !pace.hasPrefix("0"),
           let label = pace.components(separatedBy: " of 5 · ").last {
            check("\(name): the compact pace's tooltip names its level", rec.paceHelp?.contains(label) == true,
                  rec.paceHelp ?? "none")
        }
        // A left chip is its text (cut no further than its floor) or its icon alone, never an
        // icon and a bare ellipsis.
        for (role, chip) in rec.chips.sorted(by: { $0.key < $1.key }) {
            let form = chip.given >= chip.ideal - 0.5 ? "whole" : chip.given <= chip.least + 0.5 ? "icon alone" : "cut"
            check("\(name): \(role) chip is text or icon alone",
                  chip.given <= chip.least + 0.5 || chip.given >= chip.floor - 0.5,
                  "\(form): \(Int(chip.given)) pt (icon \(Int(chip.least)), floor \(Int(chip.floor)), whole \(Int(chip.ideal)))")
        }
        if let help = e.percentHelp {
            check("\(name): percent tooltip", rec.percentHelp == help, rec.percentHelp ?? "none")
        }
        for word in e.helpNames {
            check("\(name): tooltips name \(word)", rec.paceHelp?.contains(word) == true
                  && (rec.percent == nil || rec.percentHelp?.contains(word) == true), rec.paceHelp ?? "none")
        }
        for role in e.whole {
            let chip = rec.chips[role]
            check("\(name): \(role) chip drawn whole", chip.map { $0.given >= $0.ideal - 0.5 } == true,
                  chip.map { "\(Int($0.given)) of \(Int($0.ideal)) pt" } ?? "not drawn")
        }
        for role in e.comfortable {
            let chip = rec.chips[role]
            check("\(name): \(role) keeps ~20 characters", chip.map { $0.given >= $0.comfort - 0.5 } == true,
                  chip.map { "\(Int($0.given)) pt, comfort \(Int($0.comfort))" } ?? "not drawn")
        }
    }

    /// Clicks `root` at `point` (its own coordinates) with a real mouse down and up through its
    /// window, as the user would. Offscreen, a SwiftUI button is not in the accessibility tree,
    /// so this is how the probe presses one.
    static func click(_ root: NSView, at point: CGPoint) -> String {
        guard let window = root.window else { return "no window" }
        // A window that is not ordered in takes no clicks: order it in far off every display,
        // so nothing shows on the user's screen, and out again after.
        window.setFrameOrigin(NSPoint(x: -30_000, y: -30_000))
        window.orderFrontRegardless()
        defer { window.orderOut(nil) }
        let location = root.convert(point, to: nil)
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            guard let event = NSEvent.mouseEvent(with: type, location: location, modifierFlags: [],
                                                 timestamp: ProcessInfo.processInfo.systemUptime,
                                                 windowNumber: window.windowNumber, context: nil,
                                                 eventNumber: 0, clickCount: 1, pressure: 1) else { return "no event" }
            window.sendEvent(event)
        }
        return "clicked at \(Int(point.x)),\(Int(point.y))"
    }

    /// The folded `PR #n` chip's merge confirm, as ⇧⌘M and Product ▸ Merge open it: the bar drawn
    /// with its `confirmingMerge` bound to a box the probe owns, the box set, the popover checked
    /// open and drawn (bar and popover together, dark and light), then Esc checked to close it.
    /// The window is ordered in far off every display (a popover needs a window on screen).
    func driveMergeConfirm(_ name: String, _ s: AgentSession, _ u: ProfileUsage?, pr: PRStatus,
                           conversation: Conversation, width: CGFloat, dir: String,
                           check: (String, Bool, String) -> Void) async {
        for dark in [true, false] {
            let label = name + (dark ? "" : " (light)")
            let rec = StatusBarRecorder()
            let confirm = MergeConfirm()
            let hosting = NSHostingView(rootView: MergeConfirmHost(confirm: confirm, session: s, conversation: conversation,
                                                                   pr: pr, usage: u)
                .frame(width: width, height: 40)
                .environment(\.statusBarRecorder, rec)
                .environmentObject(self)
                .environment(\.colorScheme, dark ? .dark : .light))
            hosting.frame = NSRect(x: 0, y: 0, width: width, height: 40)
            let window = NSWindow(contentRect: hosting.frame, styleMask: [.borderless], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            window.contentView = hosting
            window.setFrameOrigin(NSPoint(x: -30_000, y: -30_000))
            window.orderFrontRegardless()
            defer { window.orderOut(nil) }
            hosting.layoutSubtreeIfNeeded()
            try? await Task.sleep(for: .milliseconds(400))
            check("\(label): the PR is folded to PR #n", rec.step?.prFolded == true, rec.step.map { "\($0)" } ?? "no right end")

            confirm.open = true   // what ⇧⌘M does
            try? await Task.sleep(for: .milliseconds(700))
            let popover = NSApp.windows.first {
                $0 !== window && $0.isVisible && String(describing: type(of: $0)).contains("Popover")
            }
            check("\(label): ⇧⌘M opens the merge confirm on the folded chip",
                  popover != nil && rec.mergeConfirm == "Merge PR #\(pr.number)?",
                  "\(rec.mergeConfirm ?? "no confirm drawn"); popover window \(popover.map { "\(Int($0.frame.minX)),\(Int($0.frame.minY)) \(Int($0.frame.width))×\(Int($0.frame.height))" } ?? "none")")
            if let popover {
                let file = name + (dark ? "" : "-light") + ".png"
                check("\(name) drawn\(dark ? "" : " (light)")", Self.drawTogether(window, popover, to: dir + "/" + file), file)
                // Esc: the confirm's cancel.
                if let esc = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                                              timestamp: ProcessInfo.processInfo.systemUptime,
                                              windowNumber: popover.windowNumber, context: nil,
                                              characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}",
                                              isARepeat: false, keyCode: 53) {
                    popover.makeKey()
                    popover.sendEvent(esc)
                }
                try? await Task.sleep(for: .milliseconds(600))
                check("\(label): Esc closes the merge confirm", !confirm.open && !popover.isVisible,
                      "binding \(confirm.open), popover \(popover.isVisible ? "visible" : "closed")")
            }
            confirm.open = false
            try? await Task.sleep(for: .milliseconds(300))
        }
    }

    /// The bar and its open confirm in one PNG: the confirm drawn above the bar's right end, where
    /// the folded chip is. Offscreen, AppKit pins a popover to x 0 whatever its anchor, so this
    /// placement is the probe's; the confirm itself is drawn as AppKit drew it.
    static func drawTogether(_ window: NSWindow, _ popover: NSWindow, to path: String) -> Bool {
        let bar = window.frame.size, pop = popover.frame.size, margin: CGFloat = 8
        let size = NSSize(width: max(bar.width, pop.width) + 2 * margin, height: bar.height + pop.height + 2 * margin)
        let places = [(window, NSPoint(x: margin, y: margin)),
                      (popover, NSPoint(x: margin + max(0, bar.width - pop.width), y: margin + bar.height))]
        guard let out = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width) * 2,
                                         pixelsHigh: Int(size.height) * 2, bitsPerSample: 8, samplesPerPixel: 4,
                                         hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                                         bytesPerRow: 0, bitsPerPixel: 0) else { return false }
        out.size = size
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: out)
        (window.appearance?.name == .darkAqua ? NSColor(white: 0.12, alpha: 1) : NSColor(white: 0.93, alpha: 1)).setFill()
        NSRect(origin: .zero, size: size).fill()
        for (w, at) in places {
            guard let view = w.contentView,
                  let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { continue }
            view.cacheDisplay(in: view.bounds, to: rep)
            let rect = NSRect(origin: NSPoint(x: at.x + view.frame.minX, y: at.y + view.frame.minY), size: view.bounds.size)
            if w === popover {
                // The popover's material is its frame view's, which does not draw offscreen: a
                // plain card in the appearance's popover color stands in for it.
                (w.appearance ?? window.appearance ?? NSAppearance(named: .darkAqua)!).performAsCurrentDrawingAppearance {
                    NSColor.windowBackgroundColor.setFill()
                    NSBezierPath(roundedRect: rect, xRadius: 10, yRadius: 10).fill()
                    NSColor.separatorColor.setStroke()
                    NSBezierPath(roundedRect: rect.insetBy(dx: 0.5, dy: 0.5), xRadius: 10, yRadius: 10).stroke()
                }
            }
            rep.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
        }
        NSGraphicsContext.restoreGraphicsState()
        guard let png = out.representation(using: .png, properties: [:]) else { return false }
        return (try? png.write(to: URL(fileURLWithPath: path))) != nil
    }

    func drawUsagePills(home: URL, dir: String, check: @escaping (String, Bool, String) -> Void, draw: UsageDraw) async {
        let day: TimeInterval = 86_400
        // This launch (-uiTestClaudeHome) must never read the real Keychain or call the endpoint.
        check("an isolated launch reads no real login", !self.usage.readsRealLogins,
              "readsRealLogins=\(self.usage.readsRealLogins)")
        // Half the week gone: each level's figure from the approved design.
        func usage(_ used: Double, account: String = "me@example.com") -> ProfileUsage {
            ProfileUsage(eligible: true, plan: "Max 20x", account: account,
                         usage: WeeklyUsage(utilization: used, resetsAt: Date().addingTimeInterval(3.5 * day)),
                         readAt: Date())
        }
        func expect(_ u: ProfileUsage, profile: String, pace: String?, percent: String?) -> BarExpectation {
            let now = Date()
            return BarExpectation(pace: pace, percent: percent,
                                  paceHelp: u.paceHelp(profile: profile, now: now, formatDate: UsagePills.resetText),
                                  percentHelp: percent == nil ? nil
                                      : u.percentHelp(profile: profile, now: now, formatDate: UsagePills.resetText),
                                  helpNames: ["\u{201C}\(profile)\u{201D}"] + [u.account, u.plan].compactMap { $0 })
        }
        let levels: [(String, Double, Int, String)] = [
            ("1-slow", 22.5, 1, "Slow · ends ~45%"),
            ("2-paced", 37.5, 2, "Paced · ends ~75%"),
            ("3-ideal", 47.5, 3, "Ideal · ends ~95%"),
            ("4-fast", 350 / (7 - 14.0 / 24), 4, "Fast · max ~14h early"),
            ("5-too-fast", 350 / 5.2, 5, "Too fast · max 1.8d early"),
        ]
        var tab = AgentSession(callsign: "worker", cwd: NSHomeDirectory() + "/work/app", gitBranch: "feature/ABC-1")
        tab.customName = "admiral-dev"

        /// Draws the real status bar for `s` with `u`, dark and light, and checks it against `e`.
        func drawBar(_ name: String, _ s: AgentSession, _ u: ProfileUsage?, pr: PRStatus? = nil,
                     conversation: Conversation = Conversation(), width: CGFloat = 900, _ e: BarExpectation,
                     opened: ((URL?, String) -> Void)? = nil) async {
            for dark in [true, false] {
                let rec = StatusBarRecorder()
                let measured = HeightBox()
                let link = OpenedLink()
                let view = AnyView(StatusBar(session: s, conversation: conversation, prStatus: pr,
                                             confirmingMerge: .constant(false), usage: u)
                    .fixedSize(horizontal: false, vertical: true)
                    .background(GeometryReader { g in Color.clear.onAppear { measured.height = g.size.height } })
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                    .environment(\.statusBarRecorder, rec)
                    .environment(\.openURL, OpenURLAction { url in link.url = url; return .handled }))
                let label = name + (dark ? "" : " (light)")
                await draw(name, view, NSSize(width: width, height: 40), dark) { root in
                    // The bar's row is the width less its 14 pt padding each side.
                    self.checkBar(label, rec, height: measured.height, room: width - 28, e, check: check)
                    // The PR chip leads the right end: click 20 pt into it.
                    if opened != nil, let x = rec.trailingOrigin?.x, let y = rec.trailingOrigin?.y {
                        link.press = Self.click(root, at: CGPoint(x: x + 20, y: y))
                    }
                }
                if let opened {
                    try? await Task.sleep(for: .milliseconds(300))   // the button's action runs on the next turn
                    opened(link.url, "\(label): \(link.press)")
                }
            }
        }

        for (name, used, lit, label) in levels {
            let u = usage(used)
            await drawBar("statusbar-usage-\(name)", tab, u,
                          expect(u, profile: "default", pace: "\(lit) of 5 · \(label)",
                                 percent: UsagePace.percentLabel(used)))
        }
        // Read failed / no data yet: nothing lit, never an invented level.
        let unknown = ProfileUsage(eligible: true, plan: "Max 20x", failure: .unavailable)
        await drawBar("statusbar-usage-unknown", tab, unknown,
                      expect(unknown, profile: "default", pace: "0 of 5 · Usage unavailable", percent: "\u{2014}"))
        // The profile's sign-in expired (its tabs idle for hours): unknown, and the tooltip says why.
        let expired = ProfileUsage(eligible: true, plan: "Max 20x", failure: .signedOut)
        var expiredExpect = expect(expired, profile: "default", pace: "0 of 5 · Usage unavailable", percent: "\u{2014}")
        expiredExpect.helpNames.append("sign-in has expired")
        await drawBar("statusbar-usage-signed-out", tab, expired, expiredExpect)
        // A reading over 30 minutes old is unknown too.
        var stale = usage(47.5); stale.readAt = Date().addingTimeInterval(-31 * 60)
        await drawBar("statusbar-usage-stale", tab, stale,
                      expect(stale, profile: "default", pace: "0 of 5 · Usage unavailable", percent: "\u{2014}"))
        // No usage data (no weekly limit, or never read): neither pill, not the unknown state.
        await drawBar("statusbar-usage-no-data", tab, ProfileUsage(eligible: false),
                      BarExpectation(pace: nil, percent: nil))

        // Widths. The narrowest bar is ~426 pt: the 940 pt minimum window less the expanded
        // sidebar (232) and the open Footprint panel (280).
        let pr = PRStatus(number: 4182, title: "Pace pill", url: "https://example.invalid/pr/4182", isMerged: false,
                          canMerge: true, approvals: 1, checksPassed: 12, checksRunning: 2, checksFailed: 0)
        let checklist = Conversation(plan: PlanModel(items: (1...5).map {
            PlanItem(id: "\($0)", title: "Step \($0)", state: $0 <= 2 ? .completed : .pending)
        }))
        var long = tab; long.gitBranch = "feature/ABC-1234-weekly-usage-pace-pill"
        let tooFast = usage(350 / 5.2)
        let tooFastPace = "5 of 5 · Too fast · max 1.8d early"
        var wide = expect(tooFast, profile: "default", pace: tooFastPace, percent: "67.3%")
        wide.compact = false; wide.prFolded = false; wide.whole = ["branch", "cwd", "profile"]
        await drawBar("statusbar-usage-pr-wide", long, tooFast, pr: pr, width: 1180, wide) { url, how in
            check("pr-wide: the PR chip opens its PR", url?.absoluteString == pr.url,
                  url?.absoluteString ?? "nothing opened (\(how))")
        }
        // Short of room the branch is cut to ~20 characters before the right end gives anything
        // up. Here, with a checklist, the PR's status chips still do not fit beside it: the PR
        // folds, and the percent stays off (the PR's readiness outranks it).
        await drawBar("statusbar-usage-crowded", long, tooFast, pr: pr, conversation: checklist, width: 760,
                      BarExpectation(pace: tooFastPace, percent: nil, prFolded: true,
                                     whole: ["checklist"], comfortable: ["branch"]))
        // Without the checklist, the same bar keeps the PR's status chips and cuts the branch.
        await drawBar("statusbar-usage-crowded-pr", long, tooFast, pr: pr, width: 760,
                      BarExpectation(pace: tooFastPace, percent: nil, compact: true, prFolded: false,
                                     comfortable: ["branch"]))
        await drawBar("statusbar-usage-480", long, tooFast, pr: pr, conversation: checklist, width: 480,
                      BarExpectation(pace: tooFastPace, percent: nil, prFolded: true, whole: ["checklist"]))
        await drawBar("statusbar-usage-426", long, tooFast, pr: pr, width: 426,
                      BarExpectation(pace: tooFastPace, percent: nil, prFolded: true)) { url, how in
            check("426: the folded PR chip still opens its PR", url?.absoluteString == pr.url,
                  url?.absoluteString ?? "nothing opened (\(how))")
        }
        await drawBar("statusbar-usage-426-checklist", long, tooFast, pr: pr, conversation: checklist, width: 426,
                      BarExpectation(pace: tooFastPace, percent: nil, prFolded: true, whole: ["checklist"]))
        // The folded chip keeps the merge confirm: ⇧⌘M opens it at any width, Esc closes it.
        await driveMergeConfirm("statusbar-usage-426-merge", long, tooFast, pr: pr, conversation: checklist,
                                width: 426, dir: dir, check: check)
        await driveMergeConfirm("statusbar-usage-crowded-merge", long, tooFast, pr: pr, conversation: checklist,
                                width: 760, dir: dir, check: check)
        // A login with no usage data, with a PR: the PR keeps its chips longer.
        await drawBar("statusbar-usage-426-no-data", long, ProfileUsage(eligible: false), pr: pr,
                      conversation: checklist, width: 426,
                      BarExpectation(pace: nil, percent: nil, whole: ["checklist"]))
        await drawBar("statusbar-usage-narrow", tab, usage(47.5), width: 520,
                      BarExpectation(pace: "3 of 5 · Ideal · ends ~95%", percent: "47.5%", whole: ["branch"]))

        await drawAppUsageFlow(home: home, tab: tab, check: check, draw: draw)
    }

    /// The flow the app runs: the model's own `usage`, given fixture logins, polled by its own
    /// 1 s timer (`UsageService.start`, from `AppModel.start`) for the model's own tabs, and each
    /// tab drawn through the real `DetailView`, so the selected tab shows its own profile's reading.
    private func drawAppUsageFlow(home: URL, tab: AgentSession, check: @escaping (String, Bool, String) -> Void,
                                  draw: UsageDraw) async {
        let day: TimeInterval = 86_400
        let teamDir = ClaudeProfiles.configDir(slug: "team", defaultHome: home).path
        let personalDir = ClaudeProfiles.configDir(slug: "personal", defaultHome: home).path
        let lockedDir = ClaudeProfiles.configDir(slug: "locked", defaultHome: home).path
        let resets: String = {
            let f = ISO8601DateFormatter()
            f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            return f.string(from: Date().addingTimeInterval(3.5 * day)).replacingOccurrences(of: "Z", with: "+00:00")
        }()
        func login(_ subscription: String, _ tier: String, _ token: String) -> Data {
            Data(#"{"claudeAiOauth":{"accessToken":"\#(token)","subscriptionType":"\#(subscription)","rateLimitTier":"\#(tier)"}}"#.utf8)
        }
        // Whether the pills show is the endpoint's answer, not the plan: Max 20x and Team read,
        // Pro answers with no week, and `locked`'s sign-in is refused until the repoll.
        let logins: [String: Data] = [
            ClaudeCredential.keychainService(configDir: nil): login("max", "default_claude_max_20x", "fixture-default"),
            ClaudeCredential.keychainService(configDir: teamDir): login("team", "default_raven", "fixture-team"),
            ClaudeCredential.keychainService(configDir: personalDir): login("pro", "default_claude_ai", "fixture-personal"),
            ClaudeCredential.keychainService(configDir: lockedDir): login("max", "default_claude_max_20x", "fixture-locked"),
        ]
        /// The profiles are polled at once, off the main actor: every access is locked.
        final class Fixture: @unchecked Sendable {
            private let lock = NSLock()
            private var _used: [String: Double] = ["fixture-default": 47.5, "fixture-team": 350 / 5.2]
            private var _services: [String] = []
            private var _tokens: [String] = []
            var services: [String] { lock.withLock { _services } }
            var tokens: [String] { lock.withLock { _tokens } }
            func setUsed(_ token: String, _ used: Double) { lock.withLock { _used[token] = used } }
            func read(_ service: String) { lock.withLock { _services.append(service) } }
            func fetch(_ token: String) -> Double? { lock.withLock { _tokens.append(token); return _used[token] } }
        }
        let fixture = Fixture()
        self.usage.usePoller(UsagePoller(
            readCredential: { service in fixture.read(service); return logins[service] },
            fetchUsage: { token in
                let used = fixture.fetch(token)
                // A plan without a weekly limit answers 200 with no week.
                if token == "fixture-personal" { return (200, Data(#"{"five_hour":null,"seven_day":null}"#.utf8)) }
                guard let used else { return (401, Data()) }
                return (200, Data(#"{"seven_day":{"utilization":\#(used.rounded()),"utilization_precise":\#(used),"resets_at":"\#(resets)","five_hour":null},"extra_usage":null}"#.utf8))
            }))
        check("the probe polls fixture logins", !self.usage.readsRealLogins, "readsRealLogins=false")

        // The model's own tabs: four profiles, a custom-model tab and a shell.
        var onDefault = AgentSession(callsign: "usage-default", cwd: tab.cwd, gitBranch: "feature/ABC-1")
        onDefault.customName = "admiral-dev"
        var onTeam = AgentSession(callsign: "usage-team", cwd: tab.cwd, gitBranch: "feature/ABC-1")
        onTeam.claudeProfile = "team"; onTeam.customName = "phi-lookup"
        var onPersonal = AgentSession(callsign: "usage-personal", cwd: tab.cwd, gitBranch: "feature/ABC-1")
        onPersonal.claudeProfile = "personal"; onPersonal.customName = "side-project"
        var onLocked = AgentSession(callsign: "usage-locked", cwd: tab.cwd, gitBranch: "feature/ABC-1")
        onLocked.claudeProfile = "locked"; onLocked.customName = "client-audit"
        var custom = AgentSession(callsign: "usage-kimi", cwd: tab.cwd, gitBranch: "feature/ABC-1")
        custom.providerID = "kimi"; custom.providerName = "Kimi"; custom.customName = "kimi-tab"
        var bash = AgentSession(callsign: "usage-shell", agentType: AgentType(id: "bash", displayName: "Bash",
                                executableName: "zsh", defaultArgs: ["-il"], symbolName: "terminal"),
                                cwd: NSHomeDirectory())
        bash.customName = "shell"
        let mine = [onDefault, onTeam, onPersonal, onLocked, custom, bash]
        for t in mine { self.sessions.register(t, handle: nil) }

        // The app's own timer, not a call from here: one poll per distinct profile, waited for
        // (up to 5 s) until each is recorded.
        var redraws = 0
        let watch = self.objectWillChange.sink { _ in redraws += 1 }
        let profiles: Set<String?> = [nil, "team", "personal", "locked"]
        let deadline = Date().addingTimeInterval(5)
        while Set(self.usage.readings.keys) != profiles, Date() < deadline {
            try? await Task.sleep(for: .milliseconds(100))
        }
        watch.cancel()
        check("the app's own timer polls every open profile", Set(self.usage.readings.keys) == profiles,
              self.usage.readings.keys.map { $0 ?? "default" }.sorted().joined(separator: ", "))
        check("one poll per distinct profile", fixture.services.count == 4, fixture.services.joined(separator: ", "))
        check("each profile reads its own login",
              Set(fixture.services) == Set(logins.keys), fixture.services.joined(separator: ", "))
        check("the endpoint is asked for every login, whatever its plan",
              fixture.tokens.sorted() == ["fixture-default", "fixture-locked", "fixture-personal", "fixture-team"],
              fixture.tokens.joined(separator: ", "))
        check("a new reading redraws the app's views", redraws > 0, "\(redraws) changes")
        check("no second poll within 5 minutes", self.usage.tick() == nil, "nothing due")
        check("a custom-model tab shows no usage", self.usage.reading(for: custom) == nil, "kimi")
        check("a shell tab shows no usage", self.usage.reading(for: bash) == nil, "zsh")
        check("the Team profile shows its usage", self.usage.reading(for: onTeam)?.display(now: Date()).pace != nil,
              String(describing: self.usage.reading(for: onTeam)))
        check("a profile whose answer has no week shows no usage",
              self.usage.reading(for: onPersonal)?.display(now: Date()) == .hidden,
              String(describing: self.usage.reading(for: onPersonal)))
        check("a refused first poll shows no usage, not \u{201C}Usage unavailable\u{201D}",
              self.usage.reading(for: onLocked)?.display(now: Date()) == .hidden,
              String(describing: self.usage.reading(for: onLocked)))

        /// Selects `t` and draws the real detail pane (its status bar at the bottom), dark and light.
        func drawTab(_ name: String, _ t: AgentSession, _ e: BarExpectation) async {
            self.sessions.selectedID = t.id
            for dark in [true, false] {
                let rec = StatusBarRecorder()
                let view = AnyView(DetailView().environment(\.statusBarRecorder, rec))
                let label = name + (dark ? "" : " (light)")
                await draw(name, view, NSSize(width: 900, height: 180), dark) { _ in
                    // The bar's row plus its 8 pt padding above and below.
                    self.checkBar(label, rec, height: rec.rowHeight.map { $0 + 16 }, room: 900 - 28, e, check: check)
                }
            }
        }
        func expect(_ t: AgentSession, pace: String?, percent: String?, plan: String, account: String?) -> BarExpectation {
            guard let u = self.usage.reading(for: t), pace != nil else { return BarExpectation(pace: pace, percent: percent) }
            let profile = t.claudeProfile ?? ClaudeProfiles.defaultName
            var e = BarExpectation(pace: pace, percent: percent,
                                   paceHelp: u.paceHelp(profile: profile, now: Date(), formatDate: UsagePills.resetText),
                                   percentHelp: u.percentHelp(profile: profile, now: Date(), formatDate: UsagePills.resetText),
                                   helpNames: ["\u{201C}\(profile)\u{201D}", plan])
            if let account { e.helpNames.append(account) }
            return e
        }
        await drawTab("statusbar-usage-tab-default", onDefault,
                      expect(onDefault, pace: "3 of 5 · Ideal · ends ~95%", percent: "47.5%", plan: "Max 20x",
                             account: "me@example.com"))
        await drawTab("statusbar-usage-tab-team", onTeam,
                      expect(onTeam, pace: "5 of 5 · Too fast · max 1.8d early", percent: "67.3%", plan: "Team",
                             account: "me@team.example"))
        await drawTab("statusbar-usage-tab-personal", onPersonal, BarExpectation(pace: nil, percent: nil))
        await drawTab("statusbar-usage-tab-locked", onLocked, BarExpectation(pace: nil, percent: nil))
        await drawTab("statusbar-usage-tab-custom", custom, BarExpectation(pace: nil, percent: nil))
        await drawTab("statusbar-usage-tab-shell", bash, BarExpectation(pace: nil, percent: nil))

        // Five minutes on, the default profile's usage has moved and `locked` has signed in
        // again: the app's next poll changes default's level, leaves team's alone, and shows
        // locked's pills at its first good read.
        fixture.setUsed("fixture-default", 22.5)
        fixture.setUsed("fixture-locked", 37.5)
        await self.usage.tick(now: Date().addingTimeInterval(UsageMonitor.pollInterval))?.value
        check("the repoll asks each profile once more", fixture.services.count == 8, "\(fixture.services.count) reads")
        await drawTab("statusbar-usage-tab-default-repolled", onDefault,
                      expect(onDefault, pace: "1 of 5 · Slow · ends ~45%", percent: "22.5%", plan: "Max 20x",
                             account: "me@example.com"))
        await drawTab("statusbar-usage-tab-team-repolled", onTeam,
                      expect(onTeam, pace: "5 of 5 · Too fast · max 1.8d early", percent: "67.3%", plan: "Team",
                             account: "me@team.example"))
        await drawTab("statusbar-usage-tab-locked-read", onLocked,
                      expect(onLocked, pace: "2 of 5 · Paced · ends ~75%", percent: "37.5%", plan: "Max 20x", account: nil))

        self.sessions.selectedID = nil
        for t in mine { self.sessions.delete(t.id) }
    }
}
