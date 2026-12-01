import AppKit
import SwiftUI
import AdmiralCore

/// `-probeChatSelection <dir>`: an agent reply's text can be drag-selected in the real window.
/// Seeds one ACP tab (no agent) whose reply holds a paragraph, a list, a code block and a table,
/// shows it in the main window, then for each block drags across its text with synthetic mouse
/// events, waits through several refreshes of the kind the app's 1 s tick makes, and asks the
/// window for `copy:` — what lands on the pasteboard is what was selected. Then the same in an
/// Expand window (`ExpandedMessageView`, the same renderer). The pasteboard is
/// restored before exit, on every path. Writes `<dir>/proof.txt` and exits 1 on any FAIL. Run it isolated
/// (`ADMIRAL_SUPPORT_DIR` + a unique `ADMIRAL_PROFILE`), launched with `open -n` so it starts
/// frontmost: drags only reach an active app's key window. A drag made while another app holds
/// the focus is a SKIP, and the run is then INCONCLUSIVE (exit 2), never a PASS.
extension AppModel {
    func runChatSelectionProbe(dir: String) {
        Task { @MainActor in
            var lines: [String] = []
            func check(_ name: String, _ ok: Bool, _ detail: String) {
                lines.append("\(ok ? "PASS" : "FAIL")  \(name) — \(detail)")
            }
            // The probe copies through the real general pasteboard (no isolation reaches it): keep
            // everything on it now, every type of every item, and put it back in `finish` — every
            // path ends in `exit`, which runs no `defer`.
            let board = NSPasteboard.general
            let saved: [NSPasteboardItem] = (board.pasteboardItems ?? []).map { item in
                let copy = NSPasteboardItem()
                for type in item.types {
                    if let data = item.data(forType: type) { copy.setData(data, forType: type) }
                }
                return copy
            }
            func finish() -> Never {
                board.clearContents()
                if !saved.isEmpty { board.writeObjects(saved) }
                let failed = lines.contains { $0.hasPrefix("FAIL") }
                let skipped = lines.contains { $0.hasPrefix("SKIP") }
                lines.insert("chat-selection: \(failed ? "FAIL" : skipped ? "INCONCLUSIVE" : "PASS")", at: 0)
                try? (lines.joined(separator: "\n") + "\n")
                    .write(toFile: dir + "/proof.txt", atomically: true, encoding: .utf8)
                exit(failed ? 1 : skipped ? 2 : 0)
            }
            try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
            guard ProcessInfo.processInfo.environment["ADMIRAL_SUPPORT_DIR"].map({ !$0.isEmpty }) == true else {
                check("isolated", false, "ADMIRAL_SUPPORT_DIR is not set; refusing to touch the real config")
                finish()
            }

            let (tab, reply) = seedSelectionTab()
            var found: NSWindow?
            for _ in 0..<40 {
                found = NSApp.windows.first { $0.toolbar != nil && $0.isVisible }
                if found != nil { break }
                try? await Task.sleep(for: .milliseconds(250))
            }
            guard let main = found else {
                check("window", false, "no window with a toolbar appeared")
                finish()
            }
            // The Expand window, as `ReplyView`'s button opens it: same renderer, own window.
            @MainActor func expandWindow() -> NSWindow {
                let expanded = NSWindow(contentRect: NSRect(x: 120, y: 120, width: 820, height: 640),
                                        styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
                expanded.isReleasedWhenClosed = false
                expanded.contentView = NSHostingView(rootView: ExpandedMessageView(
                    message: ExpandedMessage(text: reply, cwd: "/path/to/project", title: "select-me"))
                    .environmentObject(self).admiralAccent(accentStyle))
                return expanded
            }

            /// What the app's tick publishes for the selected tab, done by hand (probes run no timer).
            @MainActor func refreshLikeTick() {
                sessions.refreshStatuses()
                sessions.refreshChat(tab.id)
                sessions.refreshBackgroundWork(tab.id)
                objectWillChange.send()
            }

            /// `copy:` up the responder chain of `window` — of that window even when another app is
            /// in front (macOS may refuse this one activation then).
            @MainActor func copied(_ window: NSWindow) -> String {
                board.clearContents()
                var responder: NSResponder? = window.firstResponder
                while let r = responder, !r.tryToPerform(#selector(NSText.copy(_:)), with: nil) {
                    responder = r.nextResponder
                }
                return board.string(forType: .string) ?? ""
            }

            for place in ["chat", "expanded"] {
                // The Expand window is made only once the chat is done, so it can't take focus early.
                let window = place == "chat" ? main : expandWindow()
                NSApp.activate()
                window.makeKeyAndOrderFront(nil)
                for _ in 0..<50 where !(NSApp.isActive && window.isKeyWindow) {
                    try? await Task.sleep(for: .milliseconds(100))
                }
                if !(NSApp.isActive && window.isKeyWindow) {
                    lines.append("SKIP  \(place): the window never became key (another app is in front)")
                }
                try? await Task.sleep(for: .seconds(1.5))

                /// Every drawn text the window's accessibility tree offers, with its window frame.
                @MainActor func texts() -> [(text: String, rect: NSRect)] {
                    var out: [(String, NSRect)] = []
                    var stack: [Any] = [window.contentView as Any]
                    var seen: Set<ObjectIdentifier> = []
                    while let element = stack.popLast() {
                        if let object = element as? AnyObject, !seen.insert(ObjectIdentifier(object)).inserted {
                            continue
                        }
                        guard let node = element as? NSAccessibilityProtocol else { continue }
                        let text = [node.accessibilityValue() as? String, node.accessibilityLabel()]
                            .compactMap { $0 }.joined(separator: " ")
                        if node.accessibilityRole() == .staticText, !text.isEmpty {
                            let screen = node.accessibilityFrame()
                            if screen.width > 0 { out.append((text, window.convertFromScreen(screen))) }
                        }
                        stack.append(contentsOf: node.accessibilityChildren() ?? [])
                        if let view = element as? NSView { stack.append(contentsOf: view.subviews) }
                    }
                    return out
                }
                /// The window-coordinate frame of the drawn text containing `needle`.
                @MainActor func frame(of needle: String) -> NSRect? {
                    texts().first { $0.text.contains(needle) }?.rect
                }
                func mouse(_ type: NSEvent.EventType, _ p: NSPoint) -> NSEvent? {
                    NSEvent.mouseEvent(with: type, location: p, modifierFlags: [],
                                       timestamp: ProcessInfo.processInfo.systemUptime,
                                       windowNumber: window.windowNumber, context: nil,
                                       eventNumber: 0, clickCount: 1, pressure: type == .leftMouseUp ? 0 : 1)
                }
                /// A press at `from`, a drag in steps to `to`, a release — queued behind the press,
                /// since a selection tracks the drag in its own loop once the press lands.
                @MainActor func drag(from: NSPoint, to: NSPoint) {
                    for i in 1...8 {
                        let t = CGFloat(i) / 8
                        let p = NSPoint(x: from.x + (to.x - from.x) * t, y: from.y + (to.y - from.y) * t)
                        if let e = mouse(.leftMouseDragged, p) { NSApp.postEvent(e, atStart: false) }
                    }
                    if let up = mouse(.leftMouseUp, to) { NSApp.postEvent(up, atStart: false) }
                    if let down = mouse(.leftMouseDown, from) { NSApp.sendEvent(down) }
                }

                lines.append("info  \(place): drawn texts: "
                    + texts().map { "\"\($0.text.prefix(40))\" \(NSStringFromRect($0.rect))" }
                        .joined(separator: " | ").replacingOccurrences(of: "\n", with: " "))
                // A list is part of its paragraph block (one Text): the paragraph's first line is the
                // paragraph, the whole block takes the list too.
                let blocks: [(name: String, needle: String, expect: String, whole: Bool)] = [
                    ("a paragraph", "Alpha paragraph", "Alpha", false),
                    ("a list item", "Bravo list", "Bravo", true),
                    ("a code block", "charlie", "charlie", false),
                    ("a table cell", "Delta cell", "Delta", false),
                ]
                for block in blocks {
                    let name = "\(place): \(block.name)"
                    guard let rect = frame(of: block.needle) else {
                        check("\(name) is on screen", false, "no drawn text containing \"\(block.needle)\"")
                        continue
                    }
                    // Drags only reach the key window of an active app: take it back if lost.
                    if !(NSApp.isActive && window.isKeyWindow) {
                        NSApp.activate()
                        window.makeKeyAndOrderFront(nil)
                        for _ in 0..<30 where !(NSApp.isActive && window.isKeyWindow) {
                            try? await Task.sleep(for: .milliseconds(100))
                        }
                    }
                    // Inside the text's first line, from just past its start to just before its end —
                    // or, for the whole block, from its top-left corner to its bottom-right.
                    let top = rect.maxY - min(rect.height / 2, 8)
                    if block.whole {
                        drag(from: NSPoint(x: rect.minX + 1, y: top), to: NSPoint(x: rect.maxX - 2, y: rect.minY + 4))
                    } else {
                        drag(from: NSPoint(x: rect.minX + 2, y: top), to: NSPoint(x: rect.maxX - 2, y: top))
                    }
                    try? await Task.sleep(for: .milliseconds(400))
                    // macOS may hand the focus back to an app the user is working in: a drag that
                    // never reached a key window proves nothing either way.
                    guard NSApp.isActive, window.isKeyWindow else {
                        lines.append("SKIP  \(name) — the window is not key (another app is in front)")
                        continue
                    }
                    let now = copied(window)
                    check("\(name) selects by dragging", now.contains(block.expect),
                          "copied \"\(now.prefix(80))\" from \(NSStringFromRect(rect)), "
                              + "key \(window.isKeyWindow && NSApp.isActive)")
                    for _ in 0..<3 {
                        refreshLikeTick()
                        try? await Task.sleep(for: .milliseconds(1000))
                    }
                    guard NSApp.isActive, window.isKeyWindow else {
                        lines.append("SKIP  \(name) after refreshes — the window lost key")
                        continue
                    }
                    let later = copied(window)
                    check("\(name) stays selected through refreshes", later.contains(block.expect),
                          "copied \"\(later.prefix(80))\", key \(window.isKeyWindow && NSApp.isActive)")
                }
                // Across blocks: each block is its own Text, so a drag from the paragraph into the
                // code block selects within the paragraph only. Recorded, not asserted.
                if let from = frame(of: "Alpha paragraph"), let to = frame(of: "charlie") {
                    drag(from: NSPoint(x: from.minX + 2, y: from.maxY - 8), to: NSPoint(x: to.maxX - 2, y: to.midY))
                    try? await Task.sleep(for: .milliseconds(400))
                    if NSApp.isActive, window.isKeyWindow {
                        lines.append("info  \(place): paragraph → code block drag copied \""
                            + copied(window).prefix(120).replacingOccurrences(of: "\n", with: "⏎") + "\"")
                    } else {
                        lines.append("info  \(place): cross-block drag not made — the window is not key")
                    }
                }
                if let view = window.contentView,
                   let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) {
                    view.cacheDisplay(in: view.bounds, to: rep)
                    try? rep.representation(using: .png, properties: [:])?
                        .write(to: URL(fileURLWithPath: dir + "/\(place).png"))
                }
            }
            finish()
        }
    }

    /// One idle ACP tab, selected, whose only reply has one block of each kind; and that reply.
    private func seedSelectionTab() -> (AgentSession, String) {
        let base = sessions.supportDir
        let sid = UUID().uuidString.lowercased()
        var tab = AgentSession(
            callsign: "select-me", agentType: .acp(agentName: "Probe agent"), cwd: "/path/to/project",
            claudeSessionID: sid, transcriptPath: TranscriptMirror.url(base: base, session: sid).path,
            status: .idle, avatarColorHex: "#4C8DFF", avatarSymbol: "laptopcomputer")
        tab.backend = .acp(agentName: "Probe agent")
        tab.acpSessionID = "acp-select-me"
        let reply = [
            "Alpha paragraph with several words to select across.", "",
            "- Bravo list item with words to select", "- a second item", "",
            "```swift", "let charlie = \"code block words\"", "```", "",
            "| Head one | Head two |", "|---|---|",
            "| Delta cell words to select | Echo cell |",
        ].joined(separator: "\n")
        let mirror = TranscriptMirror(
            url: TranscriptMirror.url(base: base, session: sid), sessionID: sid, cwd: "/path/to/project")
        mirror.userPrompt("Show one block of each kind.")
        mirror.apply(.agentMessage(reply))
        mirror.endTurn()
        sessions.register(tab, handle: nil)
        sessions.refreshChat(tab.id)
        selectTerminal(tab.id)
        return (tab, reply)
    }
}
