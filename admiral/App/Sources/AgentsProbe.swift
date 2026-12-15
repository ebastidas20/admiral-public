import AppKit
import SwiftUI
import Vision
import AdmiralCore

/// `-probeAgentsUI <dir>`: the ACP UI drawn into PNGs from a fixture, dark and light, with no
/// agent running — Settings → Agents (empty, one valid agent with a Test connection result, one
/// passing the ignored `--dangerously-skip-permissions` with the API server on), and ACP tabs
/// registered without a process: one ready (a permission card, a queue, features off with
/// their reasons), one whose agent failed to connect (the reason and Retry). Then where an agent
/// runs and its starting options (a This Mac form with no Exec / Bridge URL, an Elsewhere one,
/// both with pickers from a fixture catalog), one tab's composer (option chips, the `/` menu, a
/// command's hint, the `@` list from fixture files) and its chat's tool cards (an output, a diff,
/// a running call with its live output). Writes `<dir>/proof.txt` and exits 1 on any FAIL.
///
/// It saves agents and writes chat fixtures, so it refuses to run without an isolated
/// `ADMIRAL_SUPPORT_DIR` (use a unique `ADMIRAL_PROFILE` too, as for every probe).
extension AppModel {
    func runAgentsUIProbe(dir: String) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            var lines: [String] = []
            func check(_ name: String, _ ok: Bool, _ detail: String) {
                lines.append("\(ok ? "PASS" : "FAIL")  \(name) — \(detail)")
            }
            func finish() -> Never {
                let failed = lines.contains { $0.hasPrefix("FAIL") }
                lines.insert("agents-ui: \(failed ? "FAIL" : "PASS")", at: 0)
                try? (lines.joined(separator: "\n") + "\n")
                    .write(toFile: dir + "/proof.txt", atomically: true, encoding: .utf8)
                exit(failed ? 1 : 0)
            }
            try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
            guard ProcessInfo.processInfo.environment["ADMIRAL_SUPPORT_DIR"].map({ !$0.isEmpty }) == true else {
                check("isolated", false, "ADMIRAL_SUPPORT_DIR is not set; refusing to touch the real config")
                finish()
            }
            func draw<V: View>(_ name: String, _ view: V, _ size: NSSize, dark: Bool) async {
                let file = name + (dark ? "" : "-light") + ".png"
                let ok = await self.renderOffscreen(view, size: size, dark: dark, to: dir + "/" + file)
                check("\(name) drawn\(dark ? "" : " (light)")", ok, file)
            }
            func settings(_ editing: AcpAgentConfig?, apiServerOn: Bool = false) -> some View {
                AgentsSettingsView(editing: editing, apiServerOn: apiServerOn)
                    .frame(width: 640).background(Theme.surface)
            }

            // Settings → Agents.
            let valid = AcpAgentConfig(
                name: "Claude Code (container)",
                launch: AcpCommand(command: "docker", args: [
                    "exec", "-i", "-w", "/path/in/container", "-e", "HOME=/home/node", "my-container",
                    "npx", "-y", "@agentclientprotocol/claude-agent-acp@0.100.0"]),
                env: ["DOCKER_CONFIG": "/path/to/docker-config", "NAME": "value"], cwd: "/path/in/container",
                workspace: .elsewhere(exec: AcpCommand(command: "docker", args: [
                    "exec", "-w", "/path/in/container", "-e", "HOME=/home/node", "my-container"])),
                defaultConfigOptions: ["model": "opus"], mcpCallbackURL: "http://host.docker.internal:4142")
            let legacy = AcpAgentConfig(
                name: "JetBrains import",
                launch: AcpCommand(command: "docker", args: [
                    "exec", "-i", "other-container", "claude-agent-acp", "--dangerously-skip-permissions"]),
                env: ["DOCKER_HOST": "unix:///var/run/docker.sock"], cwd: "/path/in/container",
                workspace: .elsewhere(exec: nil), mcpCallbackURL: "http://host.docker.internal:4142")
            self.acpAgentStore.save([])
            let collapsed = self.sidebarCollapsed
            for dark in [true, false] {
                self.acpAgentStore.save([])
                await draw("agents-empty", settings(nil), NSSize(width: 640, height: 300), dark: dark)

                self.acpAgentStore.save([valid])
                self.acpConnectionTests[valid.id] = .connected(Self.probeRecord(fork: true, list: true, git: true))
                await draw("agents-valid", settings(valid), NSSize(width: 640, height: 1180), dark: dark)

                // A new agent: This Mac, every list empty, one placeholder row each.
                await draw("agents-new", AgentsSettingsView(draft: AcpAgentDraft.new(), isNew: true)
                    .frame(width: 640).background(Theme.surface), NSSize(width: 640, height: 900), dark: dark)

                // A new agent connected by WebSocket URL, with a session `_meta`.
                var ws = AcpAgentDraft.new()
                ws.name = "Sailor"
                ws.transport = .webSocket
                ws.url = "ws://127.0.0.1:8740/acp"
                ws.sessionMetaText = #"{"agent": "researcher"}"#
                ws.cwd = "/"
                await draw("agents-new-websocket", AgentsSettingsView(draft: ws, isNew: true)
                    .frame(width: 640).background(Theme.surface), NSSize(width: 640, height: 820), dark: dark)

                // A key typed twice: refused with a message, never a silent last-wins.
                var twice = AcpAgentDraft(valid)
                let extra = twice.env.append()
                twice.env[extra] = AcpPair(key: "NAME", value: "other")
                await draw("agents-duplicate-key", AgentsSettingsView(draft: twice, isNew: false)
                    .frame(width: 640).background(Theme.surface), NSSize(width: 640, height: 1260), dark: dark)

                // With the API server feature on (the warning), drawn without starting a server.
                self.acpAgentStore.save([valid, legacy])
                await draw("agents-ignored-flag", settings(legacy, apiServerOn: true),
                           NSSize(width: 640, height: 1180), dark: dark)
                // The list alone, form closed: the warning stands at the list (both on).
                await draw("agents-api-warning", settings(nil, apiServerOn: true),
                           NSSize(width: 640, height: 360), dark: dark)
            }

            // The checks behind what was drawn, from the same Core the view reads.
            var dup = legacy
            dup.id = UUID()
            dup.name = "claude code (container)"
            check("a duplicate name is refused (any case)",
                  dup.validationErrors(among: [valid, legacy]).contains { $0.contains("already exists") },
                  dup.validationErrors(among: [valid, legacy]).joined(separator: "; "))
            var twice = AcpAgentDraft(valid)
            twice.env[twice.env.append()] = AcpPair(key: "NAME", value: "other")
            check("a duplicate env key is refused", twice.validationErrors.count == 1,
                  twice.validationErrors.joined(separator: "; "))
            check("the rows round-trip the config", AcpAgentDraft(valid).config == valid,
                  "args \(AcpAgentDraft(valid).args.rows.count) rows")
            check("the ignored flag is detected",
                  legacy.passesIgnoredSkipPermissionsFlag && !valid.passesIgnoredSkipPermissionsFlag, "legacy only")
            check("the exec runs next to the agent",
                  valid.execRunnerCommand == AcpCommand(command: "docker", args: [
                      "exec", "-w", "/path/in/container", "-e", "HOME=/home/node", "my-container"]),
                  valid.execRunnerCommand.map { ([$0.command] + $0.args).joined(separator: " ") } ?? "nil")
            check("a new agent runs on this Mac", AcpAgentDraft.new().workspace == .thisMac
                    && AcpAgentDraft.new().config.mcpCallbackURL == "http://127.0.0.1:4142", "draft.new()")

            // ACP tabs, registered without a process. Their agent is not in the store, so no
            // timer ever runs its exec.
            let fixture = self.seedACPTabsForUIProbe()
            let logURL = self.acpLogURL(for: fixture.ready)
            if let logURL {
                AcpLog.append(#"acp: -> {"id":1,"jsonrpc":"2.0","method":"initialize","params":{"protocolVersion":1}}"#,
                              to: logURL)
                AcpLog.append(#"acp: <- {"id":1,"jsonrpc":"2.0","result":{"agentInfo":{"name":"claude-agent-acp"}}}"#,
                              to: logURL)
                AcpLog.append("[claude-agent-acp] session s1 ready", to: logURL)
            }
            // R12: the tabs' agent, being renamed while they are open — refused, and said so.
            let containerBox = AcpAgentConfig(
                name: "Container box",
                launch: AcpCommand(command: "docker", args: ["exec", "-i", "my-container", "agent"]),
                cwd: "/path/in/container", workspace: .elsewhere(exec: nil),
                mcpCallbackURL: "http://host.docker.internal:4142")
            var renamed = containerBox
            renamed.name = "Container box (renamed)"
            let openNames = self.sessions.sessions.compactMap { s -> String? in
                if case let .acp(name) = s.backend { return name }
                return nil
            }
            check("renaming an agent with open tabs is refused",
                  renamed.validationErrors(among: [containerBox], openTabAgents: openNames)
                      == [AcpAgentConfig.renameWithOpenTabs], openNames.joined(separator: ", "))
            check("deleting an agent with open tabs is refused",
                  containerBox.deletionError(openTabAgents: openNames) == AcpAgentConfig.deleteWithOpenTabs,
                  openNames.joined(separator: ", "))
            for dark in [true, false] {
                self.acpAgentStore.save([containerBox])
                await draw("agents-rename-blocked", settings(renamed), NSSize(width: 640, height: 1180), dark: dark)
            }
            for dark in [true, false] {
                self.sidebarCollapsed = false
                await draw("sidebar", SidebarView(), NSSize(width: 272, height: 360), dark: dark)
                self.sidebarCollapsed = collapsed
                self.selectTerminal(fixture.ready.id)
                await draw("tab-ready", DetailView(), NSSize(width: 900, height: 620), dark: dark)
                await draw("footprint-ready", TouchedReposPanel(), NSSize(width: 280, height: 620), dark: dark)
                self.selectTerminal(fixture.failed.id)
                await draw("tab-failed", DetailView(), NSSize(width: 900, height: 620), dark: dark)
                await draw("footprint-failed", TouchedReposPanel(), NSSize(width: 280, height: 620), dark: dark)
                if let logURL {
                    await draw("acp-log", AcpLogView(title: fixture.ready.displayTitle, url: logURL),
                               NSSize(width: 860, height: 560), dark: dark)
                }
            }

            self.selectTerminal(fixture.ready.id)
            check("an ACP tab is Chat only", self.viewMode(for: fixture.ready) == .chat, "viewMode")
            check("⌘J is off on an ACP tab", !self.selectedCanToggleView, "selectedCanToggleView")
            check("fork is off with the record's reason",
                  self.forkDisabledReason(fixture.ready) == "The agent doesn't support fork",
                  self.forkDisabledReason(fixture.ready) ?? "nil")
            check("the permission card is open", self.sessions.chats[fixture.ready.id]?.isWaiting == true
                    || ChatHistory.live(base: self.sessions.supportDir, session: fixture.ready.claudeSessionID ?? "",
                                        transcriptPath: fixture.ready.transcriptPath).isWaiting,
                  "needs card")

            // Workspace, starting options, composer pickers and tool cards (one tab on a This Mac agent).
            await self.drawAcpChatImprovements(check: check) { name, view, size, dark, inspect in
                let file = name + (dark ? "" : "-light") + ".png"
                let ok = await self.renderOffscreen(view, size: size, dark: dark, to: dir + "/" + file,
                                                    inspect: inspect)
                check("\(name) drawn\(dark ? "" : " (light)")", ok, file)
            }
            await self.drawChatSurface(check: check) { name, view, size, dark, inspect in
                let file = name + (dark ? "" : "-light") + ".png"
                let ok = await self.renderOffscreen(view, size: size, dark: dark, to: dir + "/" + file,
                                                    inspect: inspect)
                check("\(name) drawn\(dark ? "" : " (light)")", ok, file)
            }
            await self.drawUsageSurface(check: check) { name, view, size, dark, inspect in
                let file = name + (dark ? "" : "-light") + ".png"
                let ok = await self.renderOffscreen(view, size: size, dark: dark, to: dir + "/" + file,
                                                    inspect: inspect)
                check("\(name) drawn\(dark ? "" : " (light)")", ok, file)
            }
            finish()
        }
    }

    /// The agent's catalog as Settings gets it: a mode and a model option.
    static let probeCatalog: [AcpConfigOption] = [
        AcpConfigOption(id: "mode", name: "Mode", description: "How the agent asks before acting",
                        category: "mode", currentValue: "default", values: [
                            AcpOptionValue(value: "default", name: "Default"),
                            AcpOptionValue(value: "acceptEdits", name: "Accept edits"),
                            AcpOptionValue(value: "plan", name: "Plan"),
                        ]),
        AcpConfigOption(id: "model", name: "Model", category: "model", currentValue: "default", values: [
            AcpOptionValue(value: "default", name: "Default (recommended)"),
            AcpOptionValue(value: "large", name: "Large model", group: "Other models"),
            AcpOptionValue(value: "small", name: "Small model", group: "Other models"),
        ]),
    ]

    /// The tab's options: the catalog, then as many more as a real agent sends (effort, two
    /// on/off toggles, a long-valued picker), so the composer's bottom row is drawn as crowded
    /// as it gets.
    static let probeTabOptions: [AcpConfigOption] = probeCatalog + [
        AcpConfigOption(id: "effort", name: "Effort", category: "thought_level", currentValue: "medium", values: [
            AcpOptionValue(value: "low", name: "Low"), AcpOptionValue(value: "medium", name: "Medium"),
            AcpOptionValue(value: "high", name: "High"),
        ]),
        AcpConfigOption(id: "fast", name: "Fast", category: "model_config", currentValue: "off", values: [
            AcpOptionValue(value: "on", name: "On"), AcpOptionValue(value: "off", name: "Off"),
        ]),
        AcpConfigOption(id: "verbose", name: "Verbose", category: "model_config", currentValue: "off", values: [
            AcpOptionValue(value: "on", name: "On"), AcpOptionValue(value: "off", name: "Off"),
        ]),
        AcpConfigOption(id: "agent", name: "Agent", currentValue: "team:reviewer", values: [
            AcpOptionValue(value: "default", name: "Default"),
            AcpOptionValue(value: "team:reviewer", name: "team:reviewer"),
        ]),
    ]

    /// Every accessibility identifier under `root` — what the probe asserts a drawn view holds.
    static func accessibilityIdentifiers(_ root: NSView) -> Set<String> {
        var out: Set<String> = []
        var stack: [Any] = [root]
        var seen: Set<ObjectIdentifier> = []
        while let element = stack.popLast() {
            if let object = element as? AnyObject, !seen.insert(ObjectIdentifier(object)).inserted { continue }
            guard let node = element as? NSAccessibilityProtocol else { continue }
            if let id = node.accessibilityIdentifier(), !id.isEmpty { out.insert(id) }
            stack.append(contentsOf: node.accessibilityChildren() ?? [])
            if let view = element as? NSView { stack.append(contentsOf: view.subviews) }
        }
        return out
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

    /// Draws one PNG (name, view, size, dark), handing the laid-out view to the last closure.
    typealias ProbeDraw = (String, AnyView, NSSize, Bool, @escaping (NSView) -> Void) async -> Void

    /// The agent workspace, starting options, composer pickers and tool cards, with their checks.
    func drawAcpChatImprovements(check: (String, Bool, String) -> Void, draw: ProbeDraw) async {
        let catalog = Self.probeCatalog
        let thisMac = AcpAgentConfig(
            name: "Local agent", launch: AcpCommand(command: "npx", args: ["-y", "<agent-package>@<version>"]),
            cwd: "/path/to/project", workspace: .thisMac, defaultConfigOptions: ["mode": "plan"],
            mcpCallbackURL: "http://127.0.0.1:4142")
        let elsewhere = AcpAgentConfig(
            name: "Agent elsewhere", launch: AcpCommand(command: "ssh", args: ["my-host", "agent-command"]),
            cwd: "/path/on/host", workspace: .elsewhere(exec: AcpCommand(command: "ssh", args: ["my-host"])),
            defaultConfigOptions: ["model": "large", "effort": "high"],
            mcpCallbackURL: "http://127.0.0.1:4142")
        acpOptionCatalogStore.save(catalog, agentID: thisMac.id)
        acpOptionCatalogStore.save(catalog, agentID: elsewhere.id)
        acpAgentStore.save([thisMac, elsewhere])

        var formIDs: [String: Set<String>] = [:]
        for dark in [true, false] {
            for (name, agent) in [("agents-this-mac", thisMac), ("agents-elsewhere-options", elsewhere)] {
                let view = AgentsSettingsView(draft: AcpAgentDraft(agent, catalog: catalog), isNew: false)
                    .frame(width: 640).background(Theme.surface)
                await draw(name, AnyView(view), NSSize(width: 640, height: 1100), dark) { host in
                    formIDs[name] = Self.accessibilityIdentifiers(host)
                }
            }
        }
        // The drawn forms' accessibility tree holds their text fields and segmented picker (not
        // their containers or menu pickers): Bridge URL is a text field, inside the same
        // Elsewhere-only branch as Exec, so its absence on This Mac is that whole branch's.
        let mac = formIDs["agents-this-mac"] ?? []
        let other = formIDs["agents-elsewhere-options"] ?? []
        check("the This Mac form is read (control)", mac.contains("agent-workspace"),
              mac.sorted().joined(separator: " "))
        check("the This Mac form has no Exec or Bridge URL", !mac.contains("agent-callback"),
              "no agent-callback")
        check("the Elsewhere form has Exec and Bridge URL (control)", other.contains("agent-callback"),
              other.sorted().joined(separator: " "))
        let macDraft = AcpAgentDraft(thisMac, catalog: catalog)
        check("This Mac starts on its catalog's pick",
              macDraft.startingOptions == ["mode": "plan"] && macDraft.catalog.map(\.id) == ["mode", "model"],
              macDraft.startingOptions.map { "\($0.key)=\($0.value)" }.joined(separator: ", "))
        let otherKeys = AcpAgentDraft(elsewhere, catalog: catalog).configOptions.rows.map(\.item.key)
            .filter { !$0.isEmpty }
        check("a key outside the catalog stays a typed row", otherKeys == ["effort"],
              otherKeys.joined(separator: ", "))

        // One tab on an agent the store doesn't hold (so no runner ever runs git): its options,
        // its commands, a failed command, a finished edit, and a command still running.
        let base = sessions.supportDir
        let sid = UUID().uuidString.lowercased()
        var tab = AgentSession(
            callsign: "tidy-api", agentType: .acp(agentName: "Probe agent"), cwd: "/path/to/project",
            claudeSessionID: sid, transcriptPath: TranscriptMirror.url(base: base, session: sid).path,
            status: .busy, avatarColorHex: "#3FB68B", avatarSymbol: "laptopcomputer")
        tab.backend = .acp(agentName: "Probe agent")
        tab.acpSessionID = "acp-tidy-api"
        tab.acpCapabilities = Self.probeRecord(fork: true, list: true, git: true)
        tab.acpConfigOptions = Self.probeTabOptions
        tab.acpCommands = [
            AcpCommandInfo(name: "review", description: "Review a pull request", hint: "<pr-number>"),
            AcpCommandInfo(name: "compact", description: "Summarize the conversation to free context"),
            AcpCommandInfo(name: "init", description: "Write a guide for this project"),
        ]
        tab.acpLiveOutput = ["t3": "  PASS  src/api/users.test.ts\n  PASS  src/api/orders.test.ts\n"
                             + "  RUNS  src/api/auth.test.ts\n"]
        let mirror = TranscriptMirror(
            url: TranscriptMirror.url(base: base, session: sid), sessionID: sid, cwd: "/path/to/project")
        mirror.userPrompt("The users endpoint returns 500 for an empty name. Fix it and run the tests.")
        mirror.apply(.toolCall(id: "t1", title: "npm test -- users", kind: "execute", status: "pending",
                               rawInput: .object(["command": .string("npm test -- users")]), locations: []))
        mirror.apply(.toolCallUpdate(id: "t1", status: nil, content: nil, locations: [],
                                     items: [.terminal(id: "t1")]))
        mirror.apply(.terminalOutput(toolCallID: "t1", data: [
            "> api@1.0.0 test", "> jest users", "",
            "  FAIL  src/api/users.test.ts", "    \u{2715} rejects an empty name (12 ms)",
            "      Expected status 400, received 500", "", "Tests: 1 failed, 7 passed, 8 total",
        ].joined(separator: "\n")))
        mirror.apply(.toolCallUpdate(id: "t1", status: "failed", content: nil, locations: []))
        mirror.apply(.agentMessage("The handler calls `name.trim()` before checking it exists. Guarding it."))
        let path = "/path/to/project/src/api/users.ts"
        mirror.apply(.toolCall(id: "t2", title: "Edit src/api/users.ts", kind: "edit", status: "pending",
                               rawInput: .object(["file_path": .string(path)]), locations: [path]))
        mirror.apply(.toolCallUpdate(id: "t2", status: nil, content: nil, locations: [], items: [
            .diff(path: path,
                  oldText: "export function createUser(req, res) {\n  const name = req.body.name.trim();\n"
                      + "  return save({ name });\n}\n",
                  newText: "export function createUser(req, res) {\n  const name = req.body.name?.trim();\n"
                      + "  if (!name) return res.status(400).send('name is required');\n"
                      + "  return save({ name });\n}\n"),
        ]))
        mirror.apply(.toolCallUpdate(id: "t2", status: "completed", content: nil, locations: []))
        mirror.apply(.toolCall(id: "t3", title: "npm test", kind: "execute", status: "in_progress",
                               rawInput: .object(["command": .string("npm test")]), locations: []))
        mirror.endTurn()
        sessions.register(tab, handle: nil)
        sessions.refreshChat(tab.id)
        let live = sessions.sessions.first { $0.id == tab.id } ?? tab

        let read = ChatHistory.live(base: base, session: sid, transcriptPath: tab.transcriptPath, tools: true)
        let tools = read.items.compactMap { item -> ChatTool? in
            if case let .tool(_, tool, _) = item { return tool }
            return nil
        }
        let shape = tools.map { tool -> String in
            let detail = switch tool.detail {
            case .none: "none"
            case .output: "output"
            case .diff: "diff"
            }
            return "\(tool.name):\(tool.status.rawValue):\(detail)"
        }
        check("the mirror reads back as three tool cards",
              shape == ["Bash:failed:output", "Edit:completed:diff", "Bash:running:none"],
              shape.joined(separator: ", "))

        func composer(_ text: String, files: [String]? = nil, width: CGFloat = 820) -> AnyView {
            AnyView(VStack(spacing: 0) {
                Spacer(minLength: 0)
                ChatComposer(session: live, isWorking: false, initialText: text, probeFiles: files)
            }
            .frame(width: width, height: 340).background(Theme.surface))
        }
        let files = ["src/api/users.ts", "src/api/users.test.ts", "src/api/orders.ts", "src/server.ts",
                     "README.md"]
        var chips: Set<String> = []
        var toolIDs: Set<String> = []
        for dark in [true, false] {
            await draw("composer-chips", composer(""), NSSize(width: 820, height: 340), dark) { host in
                chips = Self.accessibilityIdentifiers(host)
            }
            await draw("composer-chips-narrow", composer("", width: 560), NSSize(width: 560, height: 340), dark) { _ in }
            await draw("composer-slash", composer("/"), NSSize(width: 820, height: 340), dark) { _ in }
            await draw("composer-slash-hint", composer("/review "), NSSize(width: 820, height: 340), dark) { _ in }
            await draw("composer-files", composer("see @src", files: files),
                       NSSize(width: 820, height: 340), dark) { _ in }
            selectTerminal(tab.id)
            await draw("tab-tools", AnyView(DetailView().environment(\.toolCardsStartExpanded, true)),
                       NSSize(width: 900, height: 900), dark) { host in
                toolIDs = Self.accessibilityIdentifiers(host)
            }
            await draw("tab-tools-collapsed", AnyView(DetailView()), NSSize(width: 900, height: 620), dark) { _ in }
        }
        check("the composer has a chip for mode and for model",
              chips.isSuperset(of: ["acp-option-mode", "acp-option-model"]),
              chips.filter { $0.hasPrefix("acp-option") }.sorted().joined(separator: ", "))
        // The menus and cards are not in the tree (no text field or control of their own), so
        // what they show is checked from the Core they draw, and by eye in the PNGs.
        let slash = SlashCommandPicker.query(in: "/")
            .map { SlashCommandPicker.candidates($0, commands: live.acpCommands) }
        check("\"/\" opens the command menu with every command",
              slash?.map(\.name) == ["review", "compact", "init"],
              slash?.map(\.name).joined(separator: ", ") ?? "closed")
        check("a whole \"/review \" closes the menu (the hint shows instead)",
              SlashCommandPicker.query(in: "/review ") == nil
                  && live.acpCommands.first { SlashCommandPicker.insert($0) == "/review " }?.hint == "<pr-number>",
              "hint <pr-number>")
        let matches = FileMentionPicker.query(in: "see @src")
            .map { FileMentionPicker.candidates($0.partial, files: files) }
        check("\"@src\" lists the matching files", matches == Array(files.prefix(4)),
              matches?.joined(separator: ", ") ?? "closed")
        let tail = ChatTool.tail(live.acpLiveOutput["t3"] ?? "", lines: 6)
        check("the running call's live output is its tail", tail.hasSuffix("RUNS  src/api/auth.test.ts"),
              tail.replacingOccurrences(of: "\n", with: " | "))
        check("the chat view is drawn (control)", toolIDs.contains("chat-input"),
              toolIDs.sorted().joined(separator: ", "))
    }

    /// The usage display: the composer's context readout, the sidebar's compact glyph, the turn
    /// tokens under a reply (collapsed and open) and Settings → Chat's Usage card.
    func drawUsageSurface(check: (String, Bool, String) -> Void, draw: ProbeDraw) async {
        let base = sessions.supportDir
        func tab(_ name: String, used: Int) -> AgentSession {
            let sid = UUID().uuidString.lowercased()
            var s = AgentSession(
                callsign: name, agentType: .acp(agentName: "Usage agent"), cwd: "/path/to/project",
                claudeSessionID: sid, transcriptPath: TranscriptMirror.url(base: base, session: sid).path,
                status: .idle, avatarColorHex: "#4C8DFF", avatarSymbol: "laptopcomputer")
            s.backend = .acp(agentName: "Usage agent")
            s.acpSessionID = "acp-\(name)"
            s.acpCapabilities = Self.probeRecord(fork: true, list: true, git: true)
            s.contextUsage = ContextUsage(used: used, size: 1_000_000, model: "claude-opus-5-5")
            return s
        }
        let roomy = tab("roomy-context", used: 230_400)
        let tight = tab("tight-context", used: 870_000)

        func modelRow(_ model: String, _ total: Int, _ output: Int, _ cached: Int) -> JSONValue {
            .object(["model": .string(model), "token_count": .object([
                "totalTokens": .number(Double(total)), "inputTokens": .number(4),
                "outputTokens": .number(Double(output)), "cachedInputTokens": .number(Double(cached)),
                "cachedWriteTokens": .number(0)])])
        }
        let result: JSONValue = .object(["_meta": .object(["quota": .object([
            "token_count": .object(["totalTokens": .number(115_232), "inputTokens": .number(4),
                                    "outputTokens": .number(535), "cachedInputTokens": .number(60_079),
                                    "cachedWriteTokens": .number(54_614)]),
            "model_usage": .array([modelRow("claude-opus-5-5", 100_000, 400, 50_000),
                                   modelRow("claude-haiku-5", 15_232, 135, 10_079)])])])])
        let turn = TurnTokens.parse(promptResult: result)
        check("the two-model turn parses", turn?.byModel.count == 2, "\(turn?.byModel.count ?? 0) models")

        let sid = roomy.claudeSessionID ?? ""
        let mirror = TranscriptMirror(
            url: TranscriptMirror.url(base: base, session: sid), sessionID: sid, cwd: "/path/to/project")
        mirror.userPrompt("Summarize what changed in the orders module.")
        mirror.apply(.agentMessage("The orders module now validates the name before saving, and the "
                                   + "returns page lists each open return with its refund status."))
        mirror.endTurn()
        if let turn { mirror.turnUsage(turn) }
        sessions.register(roomy, handle: nil)
        sessions.register(tight, handle: nil)
        sessions.refreshChat(roomy.id)
        let live = sessions.sessions.first { $0.id == roomy.id } ?? roomy
        let liveTight = sessions.sessions.first { $0.id == tight.id } ?? tight

        let savedMode = turnTokensMode
        defer { turnTokensMode = savedMode }
        // A SwiftUI image or text never reaches the accessibility tree offscreen, so the glyph is
        // proved by drawing the row with the warning on and off, and the text by what is on the pixels.
        var readoutText: [Bool: String] = [:], footerText: [Bool: [Bool: String]] = [:]
        var tightOn: NSBitmapImageRep?, tightOff: NSBitmapImageRep?, roomyOn: NSBitmapImageRep?
        var roomyOff: NSBitmapImageRep?
        func row(_ session: AgentSession) -> AnyView {
            AnyView(VStack(spacing: 0) {
                SessionRow(session: session, collapsed: false, selected: false)
                Spacer(minLength: 0)
            }.padding(8).frame(width: 272, height: 120).background(Theme.sidebarBackground))
        }
        let savedWarning = showCompactWarning
        defer { showCompactWarning = savedWarning }
        for dark in [true, false] {
            await draw("acp-composer-context",
                       AnyView(VStack(spacing: 0) {
                           Spacer(minLength: 0)
                           ChatComposer(session: live, isWorking: false, initialText: "", probeFiles: nil)
                       }.frame(width: 820, height: 340).background(Theme.surface)),
                       NSSize(width: 820, height: 340), dark) { readoutText[dark] = Self.drawnText($0) }
            showCompactWarning = true
            await draw("sidebar-compact-glyph", row(liveTight), NSSize(width: 272, height: 120), dark) {
                if dark { tightOn = Self.bitmap($0) }
            }
            await draw("sidebar-compact-glyph-below", row(live), NSSize(width: 272, height: 120), dark) {
                if dark { roomyOn = Self.bitmap($0) }
            }
            showCompactWarning = false
            if dark {
                await draw("sidebar-compact-glyph-off", row(liveTight), NSSize(width: 272, height: 120), dark) {
                    tightOff = Self.bitmap($0)
                }
                await draw("sidebar-compact-glyph-below-off", row(live), NSSize(width: 272, height: 120), dark) {
                    roomyOff = Self.bitmap($0)
                }
            }
            showCompactWarning = true
            selectTerminal(roomy.id)
            turnTokensMode = .collapsed
            await draw("chat-turn-tokens", AnyView(DetailView()), NSSize(width: 900, height: 520), dark) {
                footerText[dark, default: [:]][false] = Self.drawnText($0)
            }
            turnTokensMode = .expanded
            await draw("chat-turn-tokens-expanded", AnyView(DetailView()), NSSize(width: 900, height: 520), dark) {
                footerText[dark, default: [:]][true] = Self.drawnText($0)
            }
            await draw("settings-chat-usage", AnyView(SettingsWindow(section: .chat)),
                       NSSize(width: 860, height: 900), dark) { _ in }
        }
        func flat(_ text: String?) -> String { (text ?? "").replacingOccurrences(of: "\n", with: " | ") }
        check("the readout text is \"ctx 230k/1M · Opus\"", live.contextUsage?.readout == "ctx 230k/1M · Opus",
              live.contextUsage?.readout ?? "nil")
        for dark in [true, false] {
            let suffix = dark ? "" : " (light)"
            check("the readout is drawn beside the send button" + suffix,
                  readoutText[dark]?.contains("230k/1M") == true, flat(readoutText[dark]))
            check("the turn's tokens are under the reply (collapsed)" + suffix,
                  footerText[dark]?[false]?.contains("535 out") == true
                      && footerText[dark]?[false]?.contains("claude-haiku-5") == false,
                  flat(footerText[dark]?[false]))
            check("the turn's tokens open on one row per model" + suffix,
                  footerText[dark]?[true]?.contains("claude-haiku-5") == true, flat(footerText[dark]?[true]))
        }
        let tightMarks = Self.changedMarks(tightOn, tightOff)
        let roomyMarks = Self.changedMarks(roomyOn, roomyOff)
        check("the glyph is on the 870k row", tightMarks?.isEmpty == false,
              "marks changed by the warning: \(tightMarks.map(String.init(describing:)) ?? "nil")")
        check("the glyph is absent on the 230k row", roomyMarks?.isEmpty == true,
              "marks changed by the warning: \(roomyMarks.map(String.init(describing:)) ?? "nil")")
    }

    /// Folded tool calls, the Activity panel, the question overlay, a wide table, an expanded
    /// message and Settings → Chat, with their checks.
    func drawChatSurface(check: (String, Bool, String) -> Void, draw: ProbeDraw) async {
        let base = sessions.supportDir
        let sid = UUID().uuidString.lowercased()
        var tab = AgentSession(
            callsign: "tidy-orders", agentType: .acp(agentName: "Probe agent"), cwd: "/path/to/project",
            claudeSessionID: sid, transcriptPath: TranscriptMirror.url(base: base, session: sid).path,
            status: .idle, avatarColorHex: "#4C8DFF", avatarSymbol: "laptopcomputer")
        tab.backend = .acp(agentName: "Probe agent")
        tab.acpSessionID = "acp-tidy-orders"
        tab.acpCapabilities = Self.probeRecord(fork: true, list: true, git: true)
        let message = [
            "Here is what to look at:", "",
            "| What to look at | URL | What you should see |", "|---|---|---|",
            "| Order detail | `http://localhost:3000/orders/1042/details?tab=history&view=full` "
                + "| A **\"Shipped\"** pill under the order number, next to the carrier name |",
            "| Returns | `http://localhost:3000/orders/1042/returns?status=open&sort=newest` "
                + "| One open return with its label link and refund status |",
        ].joined(separator: "\n")
        let mirror = TranscriptMirror(
            url: TranscriptMirror.url(base: base, session: sid), sessionID: sid, cwd: "/path/to/project")
        mirror.userPrompt("Check the orders page and list what to look at.")
        mirror.apply(.toolCall(id: "t1", title: "npm test -- orders", kind: "execute", status: "pending",
                               rawInput: .object(["command": .string("npm test -- orders")]), locations: []))
        mirror.apply(.toolCallUpdate(id: "t1", status: nil, content: nil, locations: [],
                                     items: [.terminal(id: "t1")]))
        mirror.apply(.terminalOutput(toolCallID: "t1", data: "Tests: 8 passed, 8 total"))
        mirror.apply(.toolCallUpdate(id: "t1", status: "completed", content: nil, locations: []))
        mirror.apply(.informational(text: "PreToolUse:Bash says: tests run with --maxWorkers=4", level: "notice"))
        mirror.apply(.toolCall(id: "t2", title: "Read src/orders/page.tsx", kind: "read", status: "pending",
                               rawInput: .object(["file_path": .string("src/orders/page.tsx")]), locations: []))
        mirror.apply(.toolCallUpdate(id: "t2", status: "completed", content: nil, locations: []))
        mirror.apply(.agentMessage(message))
        mirror.endTurn()
        let questions = [
            AskQuestion(question: "Which environment?", header: "Target", options: [
                AskOption(label: "Staging"), AskOption(label: "Production")],
                detail: "Staging mirrors last night's data."),
            AskQuestion(question: "Run migrations?", header: "Migrations", options: [
                AskOption(label: "Yes"), AskOption(label: "No")]),
            AskQuestion(question: "Anything else?", header: "Notes", options: []),
        ]
        ChatLedger.append(
            ChatEvent(ts: SessionManager.acpChatTimestamp(), kind: .ask, questions: questions),
            base: base, session: sid)
        sessions.register(tab, handle: nil)
        sessions.refreshChat(tab.id)
        sessions.refreshActivity(tab.id)
        selectTerminal(tab.id)
        for _ in 0..<40 {
            if sessions.chats[tab.id]?.openAsk != nil, sessions.activity[tab.id]?.count == 3 { break }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }

        let savedShow = showToolCallsInChat
        defer { showToolCallsInChat = savedShow }
        let savedFull = chatFullWidth
        defer { chatFullWidth = savedFull }
        // Everything drawn is kept per mode, so a dark-only or light-only regression fails.
        var foldedText: [Bool: String] = [:], wideText: [Bool: String] = [:]
        var step2Text: [Bool: String] = [:], settingsText: [Bool: String] = [:], summaryText: [Bool: String] = [:]
        var wide: [Bool: Set<String>] = [:], panel: [Bool: Set<String>] = [:]
        var plainBitmap: [Bool: NSBitmapImageRep] = [:], hoverBitmap: [Bool: NSBitmapImageRep] = [:]
        var advanced = AskDraft(questions: questions)
        advanced.toggle(0, 0)
        advanced.next()
        for dark in [true, false] {
            showToolCallsInChat = false
            await draw("chat-tools-folded", AnyView(DetailView()), NSSize(width: 900, height: 900), dark) {
                foldedText[dark] = Self.drawnText($0)
            }
            await draw("chat-tools-run-open",
                       AnyView(DetailView().environment(\.chatActivityRunsStartExpanded, true)),
                       NSSize(width: 900, height: 900), dark) { _ in }
            chatFullWidth = true
            await draw("chat-full-width", AnyView(DetailView()), NSSize(width: 900, height: 900), dark) { _ in }
            chatFullWidth = false
            showToolCallsInChat = true
            await draw("chat-wide-table", AnyView(DetailView()), NSSize(width: 900, height: 900), dark) {
                wide[dark] = Self.accessibilityIdentifiers($0)
                wideText[dark] = Self.drawnText($0)
                plainBitmap[dark] = Self.bitmap($0)
            }
            await draw("chat-reply-controls",
                       AnyView(DetailView().environment(\.chatControlsRevealed, true)),
                       NSSize(width: 900, height: 900), dark) { hoverBitmap[dark] = Self.bitmap($0) }
            await draw("activity-panel", AnyView(ActivityPanel()), NSSize(width: 320, height: 700), dark) {
                panel[dark] = Self.accessibilityIdentifiers($0)
            }
            let overlay = AskOverlay(questions: questions, startDraft: advanced, onSubmit: { _ in }, onCancel: {})
                .frame(width: 820, height: 460).background(Theme.surface)
            await draw("ask-overlay-step2", AnyView(overlay), NSSize(width: 820, height: 460), dark) {
                step2Text[dark] = Self.drawnText($0)
            }
            // An answered question keeps the whole question, not just its short header.
            let summary = AskSummary(questions: Self.probeAnsweredQuestions,
                                     answers: ["Staging", "Yes, then seed the demo data"])
                .frame(width: 560, alignment: .leading).padding(16).background(Theme.contentBackground)
            await draw("ask-summary", AnyView(summary), NSSize(width: 600, height: 220), dark) {
                summaryText[dark] = Self.drawnText($0)
            }
            let expanded = ExpandedMessageView(
                message: ExpandedMessage(text: message, cwd: "/path/to/project", title: "tidy-orders"))
            await draw("message-expanded", AnyView(expanded), NSSize(width: 820, height: 640), dark) { _ in }
            await draw("settings-chat", AnyView(SettingsWindow(section: .chat)),
                       NSSize(width: 860, height: 600), dark) { settingsText[dark] = Self.drawnText($0) }
        }

        let items = sessions.chats[tab.id]?.items ?? []
        check("the hook notice is a hook item",
              items.contains { if case let .hook(_, text, _) = $0 { text.hasPrefix("PreToolUse:Bash says:") }
                  else { false } }
                && !items.contains { if case let .reply(_, text, _) = $0 { text.contains("says:") } else { false } },
              "\(items.count) items")
        let runs = ChatRows.build(items, showActivity: false).compactMap { row -> [ChatItem]? in
            if case let .activity(_, run) = row { return run } else { return nil }
        }
        check("tool calls fold into one row",
              runs.count == 1 && runs.first.map(ChatRows.summary) == "2 tool calls · 1 hook notice",
              runs.map(ChatRows.summary).joined(separator: " / "))
        /// One check per mode, the mode in the name.
        func eachMode(_ name: String, _ test: (Bool) -> (Bool, String)) {
            for dark in [true, false] {
                let (ok, detail) = test(dark)
                check(dark ? name : name + " (light)", ok, detail)
            }
        }
        func flat(_ text: String?) -> String { (text ?? "").replacingOccurrences(of: "\n", with: " | ") }
        // The folded row is a SwiftUI button (not in the offscreen accessibility tree): read its label.
        eachMode("the folded row is drawn") {
            ((foldedText[$0] ?? "").contains("2 tool calls"), flat(foldedText[$0]))
        }
        let ids = (sessions.activity[tab.id] ?? []).map(\.id)
        check("activity lists calls and the notice, newest first",
              ids.count == 3 && ids[0] == "t2" && ids[2] == "t1" && ids[1].hasPrefix("hook-"),
              ids.joined(separator: ", "))
        eachMode("the activity panel is drawn with the notice") {
            let found = panel[$0] ?? []
            return (found.isSuperset(of: ["activity-panel", "activity-hook"]), found.sorted().joined(separator: " "))
        }
        eachMode("the overlay is up for three questions") {
            let text = wideText[$0] ?? ""
            let asked = text.components(separatedBy: "Which environment?").count - 1
            return (AskDraft.usesOverlay(questions) && (wide[$0] ?? []).contains("ask-overlay")
                        && text.contains("3 questions") && text.contains("Question 1 of 3") && asked == 1
                        && text.contains("mirrors last night"),   // a question's detail, under it
                    "question drawn \(asked)x | " + (wide[$0] ?? []).sorted().joined(separator: " "))
        }
        eachMode("step 2 shows Back and Next") {
            let text = step2Text[$0] ?? ""
            return (["Question 2 of 3", "Back", "Next", "Cancel"].allSatisfy(text.contains)
                        && !text.contains("Submit"), flat(text))
        }
        let linked = ChatText.attributed("`http://localhost:3000/orders/1042`", cwd: "/path/to/project",
                                         accent: AccentStyle(choice: .system))
            .runs.compactMap(\.link)
        check("a code-span URL is a link", linked == [URL(string: "http://localhost:3000/orders/1042")!],
              linked.map(\.absoluteString).joined(separator: ", "))
        eachMode("the table scrolls") { ((wide[$0] ?? []).contains("chat-table-scroll"), "chat-table-scroll") }
        // Copy and Expand show on hover only. Revealing them changes the pixels of two separate
        // marks in one row of controls (one mark would be Copy alone).
        eachMode("replies offer Expand") {
            let bands = Self.changedMarks(plainBitmap[$0], hoverBitmap[$0])
            let shown = bands.map(String.init(describing:)) ?? "n/a"
            return (bands?.contains(2) == true, "marks per changed control row: \(shown)")
        }
        eachMode("an answered question shows the whole question") {
            let text = flat(summaryText[$0])
            let words = ["TARGET", "frozen until Friday", "release window closes?", "mirrors last night", "Staging",
                         "MIGRATIONS", "seed the demo data"]
            return (words.allSatisfy(text.contains), text)
        }
        eachMode("Settings → Chat has its switch") {
            ((settingsText[$0] ?? "").contains("Show tool calls in the conversation"), flat(settingsText[$0]))
        }
    }

    /// Two answered questions whose text is far longer than their headers, so a summary that
    /// shows only the header is caught.
    static let probeAnsweredQuestions = [
        AskQuestion(question: "Which environment should the migration run against first, given that "
                        + "production is frozen until Friday when the release window closes?",
                    header: "Target", options: [AskOption(label: "Staging"), AskOption(label: "Production")],
                    detail: "Staging mirrors last night's data."),
        AskQuestion(question: "Should the migrations run now?", header: "Migrations",
                    options: [AskOption(label: "Yes"), AskOption(label: "No")]),
    ]

    /// A record as a tab would hold it once `initialize` and the probes answered.
    static func probeRecord(fork: Bool, list: Bool, git: Bool?) -> AcpCapabilityRecord {
        var caps: [String: JSONValue] = [:]
        if fork { caps["fork"] = .object([:]) }
        if list { caps["list"] = .object([:]) }
        caps["resume"] = .object([:])
        let initialize: JSONValue = .object([
            "agentInfo": .object(["name": .string("claude-agent-acp"), "version": .string("0.100.0")]),
            "agentCapabilities": .object([
                "loadSession": .bool(true), "sessionCapabilities": .object(caps),
                "mcpCapabilities": .object(["http": .bool(true)]),
            ]),
        ])
        return AcpCapabilityRecord(
            negotiated: AcpCapabilities(initializeResult: initialize), hasExec: git != nil,
            bridgeRunning: false, git: git, gh: git == true ? false : nil, ghAuthed: git == true ? false : nil)
    }

    /// Two ACP tabs on "Container box": `ready` mid-turn on a permission, with a reply in its chat
    /// and one message queued; `failed`, whose container was stopped.
    func seedACPTabsForUIProbe() -> (ready: AgentSession, failed: AgentSession) {
        let base = sessions.supportDir
        func tab(_ name: String, color: String, status: SessionStatus) -> AgentSession {
            let sid = UUID().uuidString.lowercased()
            var s = AgentSession(
                callsign: name, agentType: .acp(agentName: "Container box"), cwd: "/path/in/container",
                claudeSessionID: sid,
                transcriptPath: TranscriptMirror.url(base: base, session: sid).path, status: status,
                avatarColorHex: color, avatarSymbol: "shippingbox")
            s.backend = .acp(agentName: "Container box")
            s.acpSessionID = "acp-\(name)"
            return s
        }
        var ready = tab("fix-login", color: "#5B8CFF", status: .busy)
        ready.acpCapabilities = Self.probeRecord(fork: false, list: true, git: true)
        ready.acpQueued = ["Also update the changelog when you're done."]
        let sid = ready.claudeSessionID ?? ""
        let mirror = TranscriptMirror(
            url: TranscriptMirror.url(base: base, session: sid), sessionID: sid, cwd: "/path/in/container")
        mirror.userPrompt("The login form rejects valid emails with a plus sign. Fix it and run the tests.")
        mirror.apply(.agentMessage("The validator's regex doesn't allow `+` in the local part. "
                                   + "I've widened it and added a test case; running the suite now."))
        mirror.endTurn()
        ChatLedger.append(ChatEvent(ts: SessionManager.acpChatTimestamp(Date().addingTimeInterval(1)),
                                    kind: .needs, text: "Run npm test -- --watch=false"),
                          base: base, session: sid)

        var failed = tab("nightly-db", color: "#E8912D", status: .shell)
        failed.connectError = "the agent exited before it started: Error response from daemon: "
            + "container my-container is not running"
        for session in [ready, failed] { sessions.register(session, handle: nil) }
        sessions.refreshChat(ready.id)
        return (ready, failed)
    }
}
