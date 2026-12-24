import AppKit
import SwiftUI
import Vision
import AdmiralCore

/// `-probeChromeUI <dir>`: the ⌘ numbers, the accents and Settings → Appearance drawn into PNGs
/// from an invented fixture (11 tabs and a scratch tab, no process), dark and light, plus the REAL
/// hold-⌘ monitor fed synthetic flagsChanged/keyDown events through the app's event queue.
/// Badges are counted from pixels (offscreen SwiftUI nodes don't reach the accessibility tree) and
/// accents are compared drawn pixel to drawn pixel. Writes `<dir>/proof.txt`, exits 1 on any FAIL.
///
/// It changes the sidebar, accent and position settings, so it refuses to run without an isolated
/// `ADMIRAL_SUPPORT_DIR` (and use a unique `ADMIRAL_PROFILE`, as for every probe).
extension AppModel {
    func runChromeUIProbe(dir: String) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            var lines: [String] = []
            func check(_ name: String, _ ok: Bool, _ detail: String) {
                lines.append("\(ok ? "PASS" : "FAIL")  \(name) — \(detail)")
            }
            let saved = (self.sidebarCollapsed, self.accentChoice, self.sidebarPosition)
            @MainActor func finish() -> Never {
                (self.sidebarCollapsed, self.accentChoice, self.sidebarPosition) = saved
                let failed = lines.contains { $0.hasPrefix("FAIL") }
                lines.insert("chrome-ui: \(failed ? "FAIL" : "PASS")", at: 0)
                try? (lines.joined(separator: "\n") + "\n")
                    .write(toFile: dir + "/proof.txt", atomically: true, encoding: .utf8)
                exit(failed ? 1 : 0)
            }
            try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
            let env = ProcessInfo.processInfo.environment
            let isolated = ["ADMIRAL_SUPPORT_DIR", "ADMIRAL_PROFILE"].allSatisfy { env[$0].map { !$0.isEmpty } == true }
            guard isolated else {
                check("isolated", false, "ADMIRAL_SUPPORT_DIR / ADMIRAL_PROFILE unset; refusing to touch real config")
                finish()
            }

            // Fixture: 11 permanent tabs and a scratch tab, none with a process. An isolated
            // profile starts empty; anything else here means the fixture would mix with real tabs.
            guard self.sessions.sessions.isEmpty else {
                check("isolated", false, "the session list is not empty; refusing to mix with real tabs")
                finish()
            }
            let names = ["orders-api", "web-shop", "payments", "docs-site", "search", "mobile-app",
                         "billing", "infra", "analytics", "auth", "notifications"]
            let colors = ["#6C5CE7", "#2F6BFF", "#12B5C9", "#2BA84A", "#F4C20D",
                          "#E8912D", "#E5484D", "#EC4899", "#8E8E93"]
            for (index, name) in names.enumerated() {
                self.sessions.register(AgentSession(
                    callsign: name, cwd: "/path/to/project", status: .idle,
                    avatarColorHex: colors[index % colors.count]), handle: nil)
            }
            var scratch = AgentSession(callsign: "scratch-notes", cwd: "/path/to/project", status: .idle)
            scratch.scratch = true
            self.sessions.register(scratch, handle: nil)

            @MainActor func pause(_ seconds: Double) async {
                try? await Task.sleep(for: .milliseconds(Int(seconds * 1000)))
            }
            @MainActor func draw<V: View>(
                _ name: String, _ view: V, _ size: NSSize, dark: Bool
            ) async -> NSBitmapImageRep? {
                let file = name + (dark ? "" : "-light") + ".png"
                var rep: NSBitmapImageRep?
                let ok = await self.renderOffscreen(view, size: size, dark: dark, to: dir + "/" + file) { host in
                    rep = MainActor.assumeIsolated { Self.bitmap(host) }
                }
                check("\(name) drawn\(dark ? "" : " (light)")", ok, file)
                return rep
            }

            // Numbers, drawn: one changed band per badge (rows 1-9; not 10, 11 or the scratch row).
            for (width, label, state) in [(272.0, "expanded", false), (64.0, "rail", true)] {
                let prefix = state ? "rail" : "sidebar"
                for dark in [true, false] {
                    self.sidebarCollapsed = state
                    self.showsItemNumbers = false
                    let plain = await draw(prefix + "-plain", SidebarView(),
                                           NSSize(width: width, height: 800), dark: dark)
                    self.showsItemNumbers = true
                    let numbered = await draw(prefix + "-numbers", SidebarView(),
                                              NSSize(width: width, height: 800), dark: dark)
                    self.showsItemNumbers = false
                    let bands = Self.changedMarks(plain, numbered)
                    check("nine rows get a number (\(label))" + (dark ? "" : " (light)"),
                          bands?.count == 9, "bands: \(bands.map { "\($0.count) \($0)" } ?? "nil")")
                }
            }
            self.sidebarCollapsed = saved.0

            // Numbers, live: the real monitor, fed through the event queue the way keys arrive.
            NSApp.activate()
            for _ in 0..<30 where !NSApp.isActive { await pause(0.1) }
            lines.append("NOTE  app active: \(NSApp.isActive) (the local monitor sees queued events either way)")
            @MainActor func post(_ type: CGEventType, flags: CGEventFlags, key: CGKeyCode = 0x37) {
                guard let cg = CGEvent(keyboardEventSource: nil, virtualKey: key, keyDown: true) else { return }
                cg.type = type
                cg.flags = flags
                if let event = NSEvent(cgEvent: cg) { NSApp.postEvent(event, atStart: false) }
            }
            @MainActor func reset() async {
                post(.flagsChanged, flags: [])
                await pause(0.2)
            }
            await reset()
            post(.flagsChanged, flags: .maskCommand)
            await pause(0.8)
            check("holding ⌘ shows the numbers", self.showsItemNumbers, "showsItemNumbers=\(self.showsItemNumbers)")
            post(.flagsChanged, flags: [])
            await pause(0.2)
            check("releasing ⌘ hides them", !self.showsItemNumbers, "showsItemNumbers=\(self.showsItemNumbers)")

            await reset()
            post(.flagsChanged, flags: .maskCommand)
            await pause(0.2)
            post(.flagsChanged, flags: [])
            await pause(0.6)
            check("a quick tap shows nothing", !self.showsItemNumbers, "showsItemNumbers=\(self.showsItemNumbers)")

            await reset()
            post(.flagsChanged, flags: .maskCommand)
            await pause(0.8)
            let shown = self.showsItemNumbers
            post(.keyDown, flags: .maskCommand, key: 0x50)
            await pause(0.2)
            check("another key hides them", shown && !self.showsItemNumbers,
                  "shown=\(shown) afterKey=\(self.showsItemNumbers)")

            await reset()
            post(.flagsChanged, flags: [.maskCommand, .maskShift])
            await pause(0.8)
            check("⌘⇧ is not ⌘ alone", !self.showsItemNumbers, "showsItemNumbers=\(self.showsItemNumbers)")
            await reset()

            // Accents, drawn.
            @MainActor func sample(_ rep: NSBitmapImageRep?, _ x: CGFloat, _ y: CGFloat) -> [Int]? {
                guard let rep else { return nil }
                let scale = CGFloat(rep.pixelsWide) / max(rep.size.width, 1)
                guard let c = rep.colorAt(x: Int(x * scale), y: Int(y * scale))?
                    .usingColorSpace(.deviceRGB) else { return nil }
                return [Int(c.redComponent * 255 + 0.5), Int(c.greenComponent * 255 + 0.5),
                        Int(c.blueComponent * 255 + 0.5)]
            }
            func near(_ a: [Int]?, _ b: [Int]?) -> Bool {
                guard let a, let b else { return false }
                return zip(a, b).allSatisfy { abs($0 - $1) <= 2 }
            }
            var darkSend: [AccentChoice: [Int]] = [:]
            for dark in [true, false] {
                for choice in [AccentChoice.violet, .green] {
                    let rep = await draw("accent-\(choice.rawValue)", AccentSampler(dark: dark, choice: choice),
                                         NSSize(width: 360, height: 220), dark: dark)
                    let send = sample(rep, 16, 24), reference = sample(rep, 64, 24)
                    check("\(choice.rawValue) send button is the accent (\(dark ? "dark" : "light"))",
                          near(send, reference), "send=\(send ?? []) reference=\(reference ?? [])")
                    if dark { darkSend[choice] = send }
                }
            }
            let v = darkSend[.violet] ?? [], g = darkSend[.green] ?? []
            check("violet and green differ", !v.isEmpty && zip(v, g).contains { abs($0 - $1) > 20 },
                  "violet=\(v) green=\(g)")

            // Prominent buttons: the label reads on the accent fill (3:1 or better) in every drawn pair.
            for choice in [AccentChoice.green, .teal, .violet] {
                for dark in [true, false] {
                    let rep = await draw("prominent-\(choice.rawValue)", ProminentSampler(choice: choice),
                                         NSSize(width: 160, height: 60), dark: dark)
                    let ratio = rep.flatMap { labelContrast($0) } ?? 0
                    // The palette promises 3:1 (`GlyphContrast`); drawn text is antialiased, so its
                    // brightest pixel reads under the nominal ratio (77 % of it on some Macs). White
                    // on a dark Green or Teal fill would read ~2:1, far under either bar.
                    let tokens = AccentStyle.tokens(choice, in: NSAppearance(named: dark ? .darkAqua : .aqua)!)
                    let nominal = tokens.onAccent.contrast(with: tokens.accent)
                    check("\(choice.rawValue) prominent label reads on its fill (\(dark ? "dark" : "light"))",
                          nominal >= 3 && ratio >= nominal * 0.7,
                          "drawn \(String(format: "%.2f", ratio)):1, nominal \(String(format: "%.2f", nominal)):1")
                }
            }

            // Accents, live: a hosted view that stays alive while the choice changes under it.
            let live = NSHostingView(rootView: AccentLiveSampler().environmentObject(self))
            live.frame = NSRect(x: 0, y: 0, width: 120, height: 60)
            let liveWindow = NSWindow(contentRect: live.frame, styleMask: [.borderless], backing: .buffered,
                                      defer: false)
            liveWindow.appearance = NSAppearance(named: .darkAqua)
            liveWindow.contentView = live
            @MainActor func liveSample(_ choice: AccentChoice) async -> (send: [Int]?, reference: [Int]?) {
                self.accentChoice = choice
                await pause(0.3)
                live.layoutSubtreeIfNeeded()
                let rep = Self.bitmap(live)
                return (sample(rep, 16, 24), sample(rep, 64, 24))
            }
            let before = await liveSample(.violet), after = await liveSample(.green)
            check("a change of accent redraws a view that observes nothing",
                  near(before.send, before.reference) && near(after.send, after.reference)
                    && !near(after.send, before.send),
                  "violet=\(before.send ?? []) green=\(after.send ?? []) reference=\(after.reference ?? [])")
            liveWindow.contentView = nil
            self.accentChoice = saved.1

            // Settings → Appearance.
            for dark in [true, false] {
                let view = AppearanceSettingsView().frame(width: 640).background(Theme.surface)
                var text = ""
                _ = await self.renderOffscreen(
                    view, size: NSSize(width: 640, height: 700), dark: dark,
                    to: dir + "/appearance-settings" + (dark ? "" : "-light") + ".png") { host in
                    text = MainActor.assumeIsolated { Self.drawnText(host) }
                }
                check("Appearance has its new cards" + (dark ? "" : " (light)"),
                      text.contains("Sidebar position") && text.contains("Accent color")
                        && text.contains("Use the full window width"),
                      text.replacingOccurrences(of: "\n", with: " | ").prefix(400).description)
            }

            // An answered question in Chat keeps the whole question, not just its short header.
            let questions = [
                AskQuestion(question: "Which environment should the migration run against first, given that "
                                + "production is frozen until Friday when the release window closes?",
                            header: "Target", options: [AskOption(label: "Staging"), AskOption(label: "Production")],
                            detail: "Staging mirrors last night's data."),
                AskQuestion(question: "Should the migrations run now?", header: "Migrations",
                            options: [AskOption(label: "Yes"), AskOption(label: "No")]),
            ]
            for dark in [true, false] {
                let view = AskSummary(questions: questions).frame(width: 560, alignment: .leading)
                    .padding(16).background(Theme.contentBackground)
                var text = ""
                _ = await self.renderOffscreen(
                    view, size: NSSize(width: 600, height: 200), dark: dark,
                    to: dir + "/ask-summary" + (dark ? "" : "-light") + ".png") { host in
                    text = MainActor.assumeIsolated { Self.drawnText(host) }
                }
                let words = ["frozen until Friday", "release window closes?", "mirrors last night", "migrations run now?"]
                check("an answered question shows the whole question" + (dark ? "" : " (light)"),
                      words.allSatisfy(text.contains), text.replacingOccurrences(of: "\n", with: " | "))
            }
            finish()
        }
    }

    /// What a drawn view shows, as text. Only AppKit-backed controls (scroll views, text views)
    /// reach the accessibility tree offscreen; a SwiftUI button or toggle does not, so those
    /// are asserted from what is on the pixels.
    static func drawnText(_ host: NSView) -> String {
        guard let image = bitmap(host)?.cgImage else { return "" }
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = false
        try? VNImageRequestHandler(cgImage: image).perform([request])
        return (request.results ?? []).compactMap { $0.topCandidates(1).first?.string }.joined(separator: "\n")
    }

    static func bitmap(_ host: NSView) -> NSBitmapImageRep? {
        guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return nil }
        host.cacheDisplay(in: host.bounds, to: rep)
        return rep
    }

    /// The separate marks that differ between two draws of one view, per horizontal band of
    /// change no taller than `maxBandHeight` pt (a row of controls; bigger or stray changes
    /// elsewhere are ignored, not counted). Sizes are in points, so the backing scale
    /// does not matter. Returns one mark count per such band, nil if the draws can't be compared.
    static func changedMarks(
        _ a: NSBitmapImageRep?, _ b: NSBitmapImageRep?, maxBandHeight: CGFloat = 20, markGap: CGFloat = 2
    ) -> [Int]? {
        guard let a, let b, a.pixelsWide == b.pixelsWide, a.pixelsHigh == b.pixelsHigh,
              let pa = a.bitmapData, let pb = b.bitmapData, a.bytesPerRow == b.bytesPerRow else { return nil }
        let scale = CGFloat(a.pixelsWide) / max(a.size.width, 1)
        let bpp = a.bitsPerPixel / 8
        var changed = [[Int]](repeating: [], count: a.pixelsHigh)
        for y in 0..<a.pixelsHigh {
            for x in 0..<a.pixelsWide {
                let o = y * a.bytesPerRow + x * bpp
                if pa[o] != pb[o] || pa[o + 1] != pb[o + 1] || pa[o + 2] != pb[o + 2] { changed[y].append(x) }
            }
        }
        // Bands of rows that changed, joined across gaps under 4 pt.
        var bands: [(rows: ClosedRange<Int>, xs: [Int])] = []
        var lastRow = -1000
        for y in 0..<a.pixelsHigh where !changed[y].isEmpty {
            if CGFloat(y - lastRow) / scale <= 4, let last = bands.last {
                bands[bands.count - 1] = (last.rows.lowerBound...y, last.xs + changed[y])
            } else {
                bands.append((y...y, changed[y]))
            }
            lastRow = y
        }
        return bands.filter { CGFloat($0.rows.count) / scale <= maxBandHeight }.map { band in
            var marks = 0
            var previous = -1000
            for x in Set(band.xs).sorted() {
                if CGFloat(x - previous) / scale > markGap { marks += 1 }
                previous = x
            }
            return marks
        }
    }
}

/// The accent in one theme, for the eye and for pixels: the real send button beside a swatch
/// filled with what the palette says the accent is, over a prompt and an answer.
private struct AccentSampler: View {
    let dark: Bool
    let choice: AccentChoice

    var body: some View {
        let base = choice.swatch.map { dark ? $0.dark : $0.light } ?? SRGB(hex: 0x000000)
        let reference = AccentTokens.make(base, for: dark ? .dark : .light).accent
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 12) {
                ComposerSendButton(stop: false, hasContent: true, isWorking: false, onStop: {}, onSend: {})
                Rectangle().fill(Color(nsColor: NSColor(srgb: reference))).frame(width: 28, height: 28)
            }
            UserPrompt(text: "Ship the orders page")
            AssistantText(markdown: "Run `swift test` before merging.")
            Spacer(minLength: 0)
        }
        .padding(10)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Theme.surface)
        .admiralAccent(AccentStyle(choice: choice))
    }
}

/// The send button beside the model's accent colour; the button reads only the environment.
private struct AccentLiveSampler: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        HStack(spacing: 12) {
            ComposerSendButton(stop: false, hasContent: true, isWorking: false, onStop: {}, onSend: {})
            Rectangle().fill(model.accentStyle.color).frame(width: 28, height: 28)
        }
        .padding(10)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Theme.surface)
        .admiralAccent(model.accentStyle)
    }
}

/// A prominent button on its own, for pixels: the fill and the label it draws over it.
private struct ProminentSampler: View {
    let choice: AccentChoice

    var body: some View {
        Button("Create") {}
            .buttonStyle(.accentProminent)
            .padding(20)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Theme.surface)
            .admiralAccent(AccentStyle(choice: choice))
    }
}

/// The contrast between a prominent button's fill and its label, read off pixels: the fill is the
/// commonest colour that is not the corner's (the background), the label the colour furthest from the
/// fill inside the fill's bounds, pulled in so the rounded edge's blend is not mistaken for text.
private func labelContrast(_ rep: NSBitmapImageRep) -> Double? {
    func pixel(_ x: Int, _ y: Int) -> SRGB? {
        guard let c = rep.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { return nil }
        return SRGB(red: Double(c.redComponent), green: Double(c.greenComponent), blue: Double(c.blueComponent))
    }
    guard let background = pixel(1, 1) else { return nil }
    var counts: [SRGB: Int] = [:]
    for y in 0..<rep.pixelsHigh {
        for x in 0..<rep.pixelsWide {
            if let p = pixel(x, y), p != background { counts[p, default: 0] += 1 }
        }
    }
    guard let fill = counts.max(by: { $0.value < $1.value })?.key else { return nil }
    var box: (x0: Int, y0: Int, x1: Int, y1: Int)?
    for y in 0..<rep.pixelsHigh {
        for x in 0..<rep.pixelsWide where pixel(x, y) == fill {
            let b = box ?? (x, y, x, y)
            box = (min(b.x0, x), min(b.y0, y), max(b.x1, x), max(b.y1, y))
        }
    }
    guard let box else { return nil }
    let inset = 8
    var worst: Double?
    for y in (box.y0 + inset)..<max(box.y0 + inset, box.y1 - inset) {
        for x in (box.x0 + inset)..<max(box.x0 + inset, box.x1 - inset) {
            guard let p = pixel(x, y) else { continue }
            let ratio = p.contrast(with: fill)
            worst = max(worst ?? 0, ratio)
        }
    }
    return worst
}
