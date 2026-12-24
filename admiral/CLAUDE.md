# CLAUDE.md — Admiral developer guide

Guidance for working in `admiral/` (the native macOS Agentic Terminal Manager). Read
this first; deep dives are linked under [docs/](#docs).

## What this is

A SwiftUI + AppKit macOS app that hosts `claude` sessions (and plain `zsh` shells) in
embedded PTYs. See [`README.md`](README.md) for the product overview.

## Two build systems (know which you're in)

| Part | Built with | Tested with |
|---|---|---|
| `AdmiralCore` (headless library) | SwiftPM (`Package.swift`) | `swift test` — **fast (~10s); run this constantly** |
| `App` (the macOS app) | xcodegen → `Admiral.xcodeproj` | `xcodebuild test -only-testing:AdmiralUITests` |

**`AdmiralCore`** is pure logic with no UI/Terminal deps — models, `SessionManager`,
transcript resolution/parsing, the appearance/open-session stores, `BridgeCore`,
`MCPServer`, and the structured-output tripwire. Everything testable headless lives here. The PTY is a
`TerminalHost` protocol so tests use a `FakeTerminalHost`.

`AdmiralCore` has **zero external dependencies**. That invariant is load-bearing:
`admiral/Package.resolved` must never appear (a test asserts it), so `swift test` stays fast
and offline. Never add an external dependency to it — heavy deps belong in the **App** target.

**`App`** is the SwiftUI app + SwiftTerm + App Intents + the bundled `admiral-hook` /
`admiral-bridge-mcp` tools.

## Build / test / run

```bash
# Once per clone: reject non-Conventional commit subjects (they decide the release version)
git config core.hooksPath admiral/.githooks

# Core (do this constantly while changing AdmiralCore)
swift test

# Opt-in ACP end-to-end tests against a real agent in a container (never part of plain `swift test`)
ADMIRAL_ACP_E2E=1 ADMIRAL_ACP_E2E_CONTAINER=<container> swift test --filter AcpEndToEndTests

# App: regenerate the project after adding files or changing project.yml / deps
cd App && xcodegen generate

# Build the app
xcodebuild -project App/Admiral.xcodeproj -scheme Admiral -derivedDataPath App/build \
  build CODE_SIGNING_ALLOWED=NO

# Rendered-UI tests
xcodebuild test -project App/Admiral.xcodeproj -scheme Admiral -only-testing:AdmiralUITests \
  CODE_SIGNING_REQUIRED=NO

# Install — ONLY when the app isn't running (it hosts live PTY sessions)
pgrep -f "Admiral.app" || echo "safe to install"
rm -rf /Applications/Admiral.app && cp -R App/build/Build/Products/Debug/Admiral.app /Applications/
scripts/sign-app.sh /Applications/Admiral.app && open /Applications/Admiral.app
# …or the whole thing (test + Release build + sign + quit-running + install): scripts/release.sh
# (it stamps the build number CFBundleVersion = git commit count, so every upload is higher)
```

> **Never ad-hoc sign** (`codesign --sign -`) Admiral — always go through `scripts/sign-app.sh`
> (`make build` and `scripts/release.sh` already do). See *Signing* below.

### Signing: Developer ID on a new Mac

Admiral is signed with the Developer ID identity named by `$ADMIRAL_SIGN_ID` (hardened runtime) so
Keychain "Always Allow" and TCC grants survive rebuilds. Keychain access survives rebuilds
**only when signed by the same team** (items get a `teamid:<TEAM_ID>` partition; self-signed/ad-hoc builds are
cdhash-bound and prompt after every rebuild). With a Developer ID provisioning profile at
`App/Admiral.provisionprofile` (gitignored), secrets move to the data-protection keychain under
`<TEAM_ID>.com.pedro.admiral` instead (`Keychain.swift`; setup in docs/signing.md). On a **new Mac**, once:

```bash
# get the identity: Xcode > Settings > Accounts > Manage Certificates > + > Developer ID Application
# (Account Holder/Admin only) — OR export cert+key as .p12 from the Mac that has it (strong password), import here
export ADMIRAL_SIGN_ID="Developer ID Application: <Name> (<TEAM_ID>)"   # add to your shell rc
security find-identity -v -p codesigning   # verify "$ADMIRAL_SIGN_ID" is listed
xcrun notarytool store-credentials admiral-notary --apple-id <id> --team-id <TEAM_ID>   # app-specific password
```

Then **always** build/sign via `scripts/sign-app.sh <app>` / `scripts/release.sh` / `make build`, and
`scripts/notarize.sh` (zip → `notarytool submit --wait` → `stapler staple`) for a Gatekeeper-clean copy.

- Order: `ADMIRAL_SIGN_ID` → `Admiral Local Signing` → fail (ad-hoc only with `ADMIRAL_ALLOW_ADHOC=1`).
  Build from a shell that has read your rc, or the Developer ID is not found.
- **Fallback with no Developer ID:** `scripts/make-signing-cert.sh` creates the self-signed `Admiral Local Signing`
  (stable DR, no Team ID → Keychain prompts after each rebuild; the API does not wait on that prompt).
- **First Team-ID build on an existing install:** one Keychain prompt per old item — click **Always Allow** once.
  TCC grants are re-asked once (new designated requirement).
- Full detail: [`docs/signing.md`](docs/signing.md).

Gotchas that have bitten before:
- **Add a new App source file → `xcodegen generate`** or the build won't see it.
- Generated `Admiral.xcodeproj` is gitignored; `project.yml` is the source of truth.
- **`pgrep -x Admiral` NEVER matches.** macOS compares the full `comm`
  (`/Applications/Admiral.app/Contents/MacOS/Admiral`), so the bare name matches nothing and
  it reports "not running" for a live app. Use `pgrep -f "Admiral.app"`, and check
  `pgrep -P <pid>` for children, before touching the bundle. Replacing a running Admiral kills
  the sessions inside it — including, quite possibly, the one doing the work.
- Tabs survive a reinstall (`UserDefaults: admiral.openSessions.v1`); the *running* claude
  children do not, since they are PTY children of the app.

## Headless probes (no UI needed)

The app supports launch flags that run a task and quit — useful for verifying a real
claude spawn without driving the UI:

```bash
APP=App/build/Build/Products/Debug/Admiral.app/Contents/MacOS/Admiral
"$APP" -realCommission ~/admiral-test -realProof ~/admiral-test/proof   # spawn a real claude + dump evidence
"$APP" -probeLinkWiring /tmp/proof.txt   # link clicks route to our Handle, not SwiftTerm's -50 default
"$APP" -probePalette /tmp/proof.txt      # colors 16-255 are the standard xterm cube, not theme-derived
"$APP" -probeSurface /tmp/proof.txt      # the terminal is themed for OUR appearance, not the system's
"$APP" -probeFileDrop /tmp/proof.txt     # a Finder file drop types iTerm2's escaped paths, bracketed
ADMIRAL_DEMO=1 "$APP" -probeTitlebar ~/admiral-test/proof -probeTitlebarTranscript <jsonl>   # the header drags the window
open -n -W --env ADMIRAL_DEMO=1 --env ADMIRAL_SUPPORT_DIR=<tmp> --env ADMIRAL_PROFILE=<unique> App/build/Build/Products/Debug/Admiral.app \
  --args -probeFullScreen <proof>   # in full screen the header keeps the pane color (stealthTheme in <tmp>/config.json for Stealth)
"$APP" -probeSchedule ~/admiral-test -probeScheduleProof <file>   # a cron run + a schema run vs a real claude (isolated)
"$APP" -probeSchedulesUI <dir>    # the real sidebar + Schedules sheet drawn to PNGs, dark and light (isolated, no claude)
open -n -W --env ADMIRAL_SUPPORT_DIR=<tmp> --env ADMIRAL_PROFILE=<unique> App/build/Build/Products/Debug/Admiral.app \
  --args -probeGroupsUI <dir>     # group chat UI (sidebar, window, paused, @ picker, members, New Group, group Footprint vs a tab's, flag off) to PNGs, dark+light
open -n -W --env ADMIRAL_SUPPORT_DIR=<tmp> --env ADMIRAL_PROFILE=<unique> App/build/Build/Products/Debug/Admiral.app \
  --args -probeSheets <dir>       # Schedules + Settings close from their Close button and from Esc on a real window, then PNGs
open -n -W --env ADMIRAL_SUPPORT_DIR=<tmp> --env ADMIRAL_PROFILE=<unique> App/build/Build/Products/Debug/Admiral.app \
  --args -probeAgentsUI <dir>     # Settings → Agents (This Mac/Elsewhere, starting options, rename/delete blocked, API warning),
                                  # ACP tabs, composer (chips, / menu, hint, @ list), tool cards + live output, folded tool calls, Activity,
                                  # the question overlay, wide tables, an expanded message, Settings → Chat (incl. Usage), the status
                                  # bar's context chip (ring normal/near/compacted/agent gone, a Claude tab's, icon alone at 426 pt)
                                  # and its hover texts, the compact glyph, per-turn tokens (ACP, and a Claude tab's from its
                                  # transcript); fixtures to PNGs, dark+light, no agent
open -n -W --env ADMIRAL_SUPPORT_DIR=<tmp> --env ADMIRAL_PROFILE=<unique> App/build/Build/Products/Debug/Admiral.app \
  --args -probeProfilesUI <dir>   # Settings → Profiles (folder restriction on/off/empty) + the profile pill; fixtures to PNGs, no claude, no ~/.claude-*
                                  # also the "!" and zZ badges, the asleep panel, Settings → Sessions' sleep hours, and a live sleep → Awake
                                  # and the status bar's weekly-usage pills: 5 levels, unknown, expired sign-in, stale, no usage data, tooltips,
                                  # widths down to 426 pt with a PR + checklist (one line, no overflow), a PR chip click, the folded
                                  # chip's merge confirm (open + Esc), and the app's own UsageService timer polling 4 profiles
                                  # (fixture logins: Max 20x, Team, a Pro answer with no week, a refused first poll), drawn through DetailView
                                  # and Workspaces (WorkspacesProbe.swift): Settings → Workspaces (empty, list, missing folder, Add sheet
                                  # incl. name taken, Remove confirm), the New form's Workspace menu / Other folder / bash form, the
                                  # workspace_* tool texts, and a real commission under a profile trusting the folder in that profile's
                                  # .claude.json only (an untrusted workspace writes nothing)
open -n -W --env ADMIRAL_SUPPORT_DIR=<tmp> --env ADMIRAL_PROFILE=<unique> App/build/Build/Products/Debug/Admiral.app \
  --args -probeRunsUI <dir>       # agent schedule in the Schedules sheet, background strip + popover (PTY and ACP), dark+light
open -n -W --env ADMIRAL_SUPPORT_DIR=<tmp> --env ADMIRAL_PROFILE=<unique> App/build/Build/Products/Debug/Admiral.app \
  --args -probeChromeUI <dir>     # hold-⌘ numbers (pixels + the real monitor), accents, prominent-button labels, Appearance; dark+light
open -n -W --env ADMIRAL_SUPPORT_DIR=<tmp> --env ADMIRAL_PROFILE=<unique> App/build/Build/Products/Debug/Admiral.app \
  --args -probeChatSelection <dir> # drag-select a reply's paragraph/list/code/table cell, in Chat and Expand, through refreshes
                                  # (needs the focus: a drag while another app is in front is SKIP → INCONCLUSIVE, exit 2)
open -n -W --env ADMIRAL_SUPPORT_DIR=<tmp> --env ADMIRAL_PROFILE=<unique> --env ADMIRAL_SCROLL_FIXTURE=<mirror.jsonl> \
  App/build/Build/Products/Debug/Admiral.app --args -probeChatScroll <dir> -uiTestClaudeHome <empty dir>
                                  # frame pacing while Chat scrolls a fixture up through its pages and back, idle and busy
                                  # (comet rings + pulse), each with Show tool calls on and folded (ADMIRAL_SCROLL_TOOLCALLS=
                                  # on|off for one); realistic (24 tabs, two streaming) and the page seam (up to a page, back
                                  # and forth, bottom, back up: page loads, drops, first measures; the table's rows
                                  # created/reused/measured and height notes), before and after the
                                  # accessibility tree is live (+ax); measured; then asserted (folded): the place holds through ticks and a new
                                  # item, paging keeps it, Jump to latest lands (twice), a taller composer keeps a reader at
                                  # the bottom there (one scrolled up stays put), tables/code blocks scroll on an overlay
                                  # scroller (the chat keeps the system style; overlay-scroller.png mid-scroll).
                                  # ADMIRAL_SCROLL_ONLY=assert runs the asserting phase alone (~1 min); =wheel the realistic
                                  # scenarios alone, driven by synthetic trackpad events handed to the chat's scroll view
                                  # (phases + momentum; UNVERIFIED — trust it only when its passes show live scrolls > 0
                                  # and points scrolled; ADMIRAL_SCROLL_DRIVE=wheel drives any run that way). Probe tabs
                                  # carry option chips. Each pass: root layouts/s, publishes/s by source (manager fields,
                                  # goals, usage, the forward throttle's sent/folded), the chat's fitting-size asks.
                                  # scroll.json/.txt + PNGs; exit 1 = FAIL,
                                  # 2 = INCONCLUSIVE (window not key — keep it in front; the fixture is real content: never commit it)
```

`WorkspacesUITests` drives the same flows on the real window (add/rename/untrust/remove, Other folder
saved on Create, menu pick/⌘O/Esc/Manage). Run it only under another bundle id, so XCTest's
terminate-before-launch can never reach the installed Admiral:
`xcodebuild test … -only-testing:AdmiralUITests/WorkspacesUITests PRODUCT_BUNDLE_IDENTIFIER=com.pedro.admiral.wstest`
(it needs macOS Automation Mode, which asks for a password the first time).

`-probeTitlebar` guards a **silent** regression: the header looks right, its buttons work, and
dragging it doesn't move the window. The window server does that drag, from a region AppKit
hands it, and SwiftUI subtracts anything hit-testable under the titlebar from that region — a
`.toolbarBackground` color, or a pane's `.background(color)`, which extends up into the titlebar by
default. So the header color is one non-hit-testable fill behind the panes (`RootView`), the
toolbar background stays hidden, pane fills use `paneBackground` (stops at the header), and the
panes are clipped at the header so a scrolled chat can't show through it. The probe reads AppKit's
own description of the region and asserts the empty header is in it, the buttons are not, the
header keeps the pane color (in Chat too, with a transcript), and the edge buttons still click.
It runs in **both sidebar positions** and clicks each end's button, expecting the pane at that edge to
toggle (`WindowLayout.leadingToggle` / `trailingToggle`). It opens, activates and clicks a real window,
so run it isolated (`ADMIRAL_SUPPORT_DIR` + a unique `ADMIRAL_PROFILE`). Mutation-test by restoring `.toolbarBackground(Theme.surface, …)` +
`.toolbarBackgroundVisibility(.visible, …)` (the region goes empty) or one pane's
`.background(color)` (that pane's stretch of header stops dragging); the probe must FAIL.

`-probeFileDrop` drives a fresh spawn through AppKit's drop entry points and reads what reaches
the PTY. SwiftTerm registers for no drag types, so `AdmiralTerminalView` (what `spawn` creates)
registers for file URLs and types `TerminalDrop`'s text — iTerm2's escaping, space-joined, one
trailing space — inside bracketed-paste markers while the program has that mode on. Mutation-test
by dropping `registerForDraggedTypes` (AppKit then never routes a drag to the view — silently)
or the bracketing; the probe must FAIL.

`-probeSurface` forces the split that once turned every terminal white — macOS in **light**,
Admiral in **dark** — and asserts the emulator's default background and the view's layer are
both `#121212`, then flips the theme and asserts the **same** terminal relights to `#FFFFFF`.
SwiftTerm bakes whatever color it is handed into a `CGColor` on the view's layer, and since
upstream `e4f31b0` that layer *is* the default background (runs carrying it are no longer
filled). So a dynamic `NSColor` freezes at whatever `NSAppearance.current` was at assignment —
the system's, since the view isn't in the window yet. `Theme.resolved` flattens it against
`SwiftTermHost.appearance` instead, and `AppModel` pushes that from `themeMode`.
Mutation-test both halves: hand `Theme.surfaceNS` over dynamically → the dark checks FAIL;
drop the re-apply loop in `appearance`'s `didSet` → the relit checks FAIL.
**SwiftTerm is pinned to one `revision:` in `App/project.yml`** (it once rode `branch: main`,
and two Macs on the same commit ran different SwiftTerms). Bump that revision on purpose to take
upstream changes, and run this probe after a clean build when you do.

`-probePalette` queries the live emulator over OSC 4. It guards a **silent** regression:
SwiftTerm's `TerminalOptions` defaults `ansi256PaletteStrategy` to `.base16Lab`, which
re-derives colors 16–255 from the terminal's background/foreground every time either is
assigned — so the themed surface drags the whole cube and 256-color TUIs wash out in dark
mode (index 214 → `#ba8425` instead of `#ffaf00`). `SwiftTermHost.pinStandardPalette`
pins `.xterm`; mutation-test by commenting that call out — the probe must FAIL.

This spawns a **separate** process from the build products, so it never touches an installed,
running Admiral. It leaves a real session dir under
`~/Library/Application Support/Admiral/sessions/<token>/` — inspect its `settings.json` to see
exactly what `commission` injected, then remove it. Use a scratch dir under your home (e.g. `~/admiral-test`) as the cwd, not `/tmp`.

## Architecture in one screen

- **`SessionManager`** (Core, `@MainActor`) — owns the tabs, each through one
  `SessionDriver` in `drivers` (it was `handles`, PTY only): `PTYSessionDriver` turns every
  input funnel into bytes on a `TerminalHandle`, `AcpSessionController` into ACP JSON-RPC. The
  backend is decided once, at launch, by which driver a tab gets — never re-asked at a call
  site (`AgentSession.backend`). `commission` spawns
  `claude` inside an interactive login zsh with a deterministic `--session-id`, strips
  Claude-Code env markers (so the child persists its own transcript), sets
  `TERM_PROGRAM=Admiral`, and restores per-**session** appearance (keyed by session id).
  The command line comes from `LaunchOptions` (**Settings → Sessions**, persisted by
  `LaunchOptionsStore`, re-read at every commission): *managed* (default) runs
  `command claude` with app-owned flags (permission mode, optional
  `APPEND_SYSTEM_PROMPT.md` append, extra flags) so personal shell functions/aliases are
  skipped and any machine behaves the same; toggled off, it runs plain `claude` and the
  user's shell config decides.
  `delete`, `move` (reorder), `rename`, `setAppearance`, `setTeam` (a UI-side team label —
  never passed to claude, not exposed over the bridge). Restores sessions on launch via `OpenSessionsStore`
  (resume if a transcript exists, else recreate at the id).
  `claude` session is *managed* (carries the `--session-id` placeholder → transcript,
  restore, injected hooks + bridge MCP); a **Bash** session (`bashAgentType`, `zsh -il`) is
  *unmanaged* — no session-id, transcript, hook, or restore.
  `commission` injects two per-session files symmetrically, each best-effort (the flag is
  appended only if the file was written, since a missing path makes claude refuse to launch):
  `--settings` (hooks) and `--mcp-config` (the bundled bridge relay).
- **Custom model — per tab, never global.** `CCSwitchCatalog` reads the [CC Switch](https://github.com/farion1231/cc-switch)
  app's SQLite config **read-only** (`~/.cc-switch/cc-switch.db`, or the folder/file picked in Settings →
  Sessions → Choose…, kept as a security-scoped bookmark so a sandboxed build can still read it —
  `CCSwitchCatalog.load(bookmark:)` is the one entry point; WAL → falls back to a temp copy) and offers its Claude configs. Ticking "Use custom model" on the New-session form
  launches that tab with the config's env (`ANTHROPIC_BASE_URL`, `ANTHROPIC_AUTH_TOKEN`, the
  model names) written into **that session's `--settings` file** — claude's highest-precedence
  settings source, so it wins over `~/.claude/settings.json`, and the token stays out of
  `ps eww` (the file is `0600`). Admiral never writes to CC Switch or to the global config, and
  no other tab is affected. Settings → Sessions picks *which* config the checkbox means;
  choosing there launches nothing. The provider id rides on `AgentSession` and
  `OpenSessionRecord`, so reload/fork/restore come back on the same endpoint (re-resolved
  through `providerResolver`, which picks up a token rotated in CC Switch). Two caveats worth
  knowing: a custom-provider tab loses claude.ai-hosted connectors (another auth source takes
  precedence over the claude.ai login), and an unknown model name assumes a 200k window unless
  it carries a `[1M]` suffix.
- **Workspaces — named folders, picked in New Session.** `WorkspaceStore` (Core,
  `<support>/workspaces.json`, 0600) holds `SavedWorkspace {id, name, folder, trusted}`: names
  unique case-insensitively, the folder stored `~`-abbreviated and compared expanded, the order
  the menu shows, and the last-used one (the New form starts there; with none saved it opens on
  Other folder). Settings → Workspaces edits it (saves as typed); the New form's Workspace
  menu (claude and bash tabs on this Mac — ACP agents keep their own folder field) picks from it
  and can save a typed folder on Create. **Trust:** when a managed claude tab is commissioned in
  a folder *equal* to a trusted workspace's, `SessionManager` marks it accepted via
  `ClaudeProjectTrust.ensureAccepted` in **that tab's profile's** `.claude.json`
  (`ClaudeProfiles.globalConfigURL`) before spawn — so no "Do you trust this folder?" under any
  profile. Subfolders are not trusted by this. MCP: `workspace_list`, and `workspace_add` /
  `_update` / `_remove` (explicit ask only); none are offered to ACP tabs.
- **Hooks — Admiral does NOT govern.** Governance is `hookd` (a separate repo), a
  Python daemon registered globally in `~/.claude/settings.json`, so it covers every session
  rather than only the ones Admiral launched. Admiral injects a settings file carrying only the
  events its **own** features need, each with no other delivery path: `PostToolUse` (the
  touched-repos log: file writes, and git-writing shell commands — PTY Bash, ACP `execute`,
  and the transcript seed alike, real repos only, each starting from the shell's running
  directory, since a `cd` lasts across calls; `TouchTargets`/`ShellTouch`), `Stop` (the
  structured-output tripwire that drives
  `set_structured_output` — one file holding a **slot per `ArmType`** (`api`/`watchdog`/`goals`),
  each with its own schema and budget; a Stop block carries one reason, so the
  highest-priority armed slot wins the turn and only its blocks move; then, if nothing is
  owed, one goal-review block when the turn ends with goals open), `UserPromptSubmit`
  (the watchdog's prompt log, plus the open-goals reminder — sent in full only when it
  changed, tracked in `goals/<sid>.reminded`, since hook context stays until compaction),
  `SessionStart` (matcher `clear|compact` only: forgets that marker so the reminder goes out
  in full again), and the **Chat view**'s three:
  `UserPromptSubmit`/`Stop`/`Notification` append to the chat ledger, and `PreToolUse`
  (matcher `AskUserQuestion` only) denies the built-in while the tab shows Chat. An API
  tool tab (`POST /v1/messages` with `tools`, see `docs/client-tools.md`) registers that
  hook with no matcher and denies every tool that is not `mcp__client__*`; its
  UserPromptSubmit context is the client catalog instead of the goals reminder. **A hook's plain stdout is never
  shown in the transcript** — it reaches the model and nobody else. Anything the *user* must
  see goes in `systemMessage`; the model's half is `hookSpecificOutput.additionalContext`
  (UserPromptSubmit) or `reason` (Stop). `GoalsReminder` hand-builds both, so the bytes are
  assertable and mutation-tested. Every arm needs `ADMIRAL_SESSION` (the helper is a no-op
  without it). The bundled `admiral-hook`
  helper **always exits 0** — a Stop block is conveyed purely by the stdout JSON, so a wrong key
  silently stops it working. Another event here means a new Admiral feature — never a rule.
  An **ACP tab** takes no `--settings` file, so nothing runs `admiral-hook`: `AcpHookAdapter`
  calls the same `HookDispatcher` arms in-process at the ACP moments (prompt out →
  `UserPromptSubmit`, `end_turn` → `Stop`, a completed edit → `PostToolUse`, compaction →
  `SessionStart`). All goal arms obey the Goals switch (`GoalsSwitch`, `<base>/goals/off`,
  Settings → Watchdog → Goals, default on): off, no reminder, no review, no goals nudge.
- **Native notifications** — Claude Code never emits OSC 9/777 under `TERM_PROGRAM=Admiral`
  (its `auto` channel finds no method; `preferredNotifChannel` is a global `~/.claude.json`
  key with no env/flag override, so Admiral does not touch it). Instead the hooks notify:
  terminal-mode `PreToolUse`/`AskUserQuestion` → "@CALLSIGN is asking" + first question;
  `Notification` types `permission_prompt`/`elicitation_dialog`/`idle_prompt`/
  `agent_needs_input` → "@CALLSIGN needs you" (`HookNotification` maps payload → note).
  The helper delivers over the bridge socket (`HookNotifier`, 1.5 s bound, best effort) as a
  `notify` tool call with internal `kind`/`title_suffix` args → `BridgeCore.notify` →
  `NotificationService.post(kind:…)`. **That `post` is the only gate**: master
  `admiral.notificationsEnabled` plus `admiral.notify.{question,needsInput,terminal,done,nudge}`
  (all default on except `nudge`, default off; `NotificationPolicy`), so OSC, hooks, the bridge `notify` tool, and the
  watchdog "claims done" / goals-met (`.done`) can't bypass Settings → Notifications. Viewing a tab (app active +
  selected) suppresses `terminal`/`needsInput` only. Only "done" notifies (watchdog `.notifyDone`,
  goals `.notifyAllDone`); the nag/probe nudges are typed into the tab and post nothing — `.nudge`
  (default off) is reserved so any future nudge notification is opt-in. Existing tabs keep old hook files
  until restarted. **Asking for the user is one routine**: `notify` (the standing instructions,
  `AttentionInstructions`, tell every session to call it whenever it needs the user's input; the text is
  editable at `<support>/attention-instructions.txt` — absent or blank = the built-in, like `GoalGuidance` —
  and a `<support>/attention-off` marker switches the paragraph off, both in Settings → Notifications → Asking
  for you, read as `initialize` answers so they apply to the next session, not a running one),
  the built-in AskUserQuestion (via the hook's `notify`), the chat mirror (`notifyAsking`) and an
  ACP question all raise `AgentSession.needsAttention` (`NotificationKind.raisesAttention`), whatever
  the toggles say. It draws the amber "!" badge on the tab's avatar and, on the Dock icon, the
  number of tabs that need the user (`DockAttention`), and clears when the tab is selected or the
  user types or answers in it. Settings → Notifications "Notify with" (`NotificationStyle`,
  `admiral.notify.style`: banners / badge / both, default both; Off is the master switch) picks the
  channels: banners, and/or the badge — with the badge on, any notification that passes the gate
  also badges its tab (`NotificationService.onAttention` → `AgentSession.hasNotice`) unless it is being
  viewed. A notice only draws: tab sleep reads `needsAttention` alone, since every idle tab gets a notice.
  It also clears when Admiral comes to the front on that tab, and when the tab sleeps. `needsAttention`
  is kept whatever the setting; only drawing the badge obeys it (`NotificationStyle.badgeShown`).
- **Goal guidance is data, not a literal** — `GoalGuidance` reads
  `<supportDir>/goal-guidance.txt` (plain prose; absent or blank = the built-in), and
  `tools/list` splices it into both `set_goal` descriptions *as it answers*, so an edit lands
  on the next session without an app restart. It steers between the two ways a goal goes bad:
  unsettleable ("make auth robust") and mechanical ("swift test passes" — provable, but true
  of every task ever asked). The enforced limits are appended by code, never by the file.
- **PR watch** — `PRWatchService` polls `gh` for the PRs on the repos a session has written to
  and injects when one moves (blocked/mergeable/merged, checks, approvals); the `pr_status`
  tool reads the same record on demand. It runs **only where that session's watchdog is
  armed** — the gate is the cost control, not a preference, or Admiral becomes a GitHub poller
  for every idle tab. What it compares is a coarse `PRDigest` (state × checks × approvals),
  because raw check counts churn all through a CI run and would inject a dozen times.
  `<base>/pr-watch/<session>.json` records what the session was **told**, separately from what
  was merely polled: that split is what lets news held while a session cannot be typed to be
  delivered later instead of lost, and what stops a relaunch or a `--resume` from announcing
  everything again. It is delivered **at once, busy or idle** (claude takes a mid-turn
  message); only an open dialog (claude's `"waiting"`) or a claude that is not running holds it.
- **Weekly usage pills** — on any login whose usage endpoint reports a week (Max, Team, …), the
  status bar's right end shows the weekly pace (five chevrons, `UsagePace`) and the percent used,
  for the **tab's own Claude profile**. The data decides, never the plan (`rateLimitTier` is only
  the tooltip's plan name). `UsageService` (App, its own 1 s timer, started by
  `AppModel.start()` before any probe branches off) polls once per distinct profile with an open
  Claude tab (launch, a new profile, every 5 min). It reads that profile's Keychain login with
  `/usr/bin/security` (service `ClaudeCredential.keychainService` — Claude Code's sha256 of the
  `CLAUDE_CONFIG_DIR` that `SessionManager.claudeConfigDir(profile:)` makes, so launch and read
  never diverge) and, for any login with an access token, `GET /api/oauth/usage`
  (`UsagePoller.poll`): 200 with a `seven_day` that parses reads; 200 with no `seven_day` (a plan
  without a weekly limit) hides both pills; 401/403/no answer fails; no login hides and asks
  nothing. A profile's pills stay hidden until its first good read (`UsageMonitor.record`): before
  the first poll lands, and through failures before any read, so a plan without usage data or a
  flaky first poll never draws "Usage unavailable". After a read, a failure shows unknown (a
  401/403 tooltip says the sign-in expired: claude renews the token only while it runs), and a
  reading over 30 min old is unknown, never an old level. Shells and custom-model tabs bill no plan (`billsClaudePlan`); an ACP tab
  shows its agent's pushed reading instead (`SessionManager.agentUsage`). Test and probe
  launches (`-uiTestClaudeHome`, a test executable, an isolated `ADMIRAL_SUPPORT_DIR`) read no real
  login (`UsagePoller.readsRealLogins`); `ADMIRAL_USAGE_LIVE=1` opts an isolated dev build back in.
- **Status bar stays one line** — `StatusBarRow` (a `Layout`) fits the bar with `StatusBarFit`
  (Core): left chips are cut to ~20 characters first, then the right end steps down (pace words,
  percent pill, PR status chips folded to `PR #n`; the percent never returns over a folded PR),
  then the left chips are cut further, to `cutFloor` (icon + ~4 characters), and under that drawn
  as their icon alone (value in the tooltip). A word of 8 characters or fewer is never cut. The
  checklist count is never cut. The narrowest bar is ~426 pt (minimum window, sidebar expanded,
  Footprint open); the profiles probe asserts no overflow there, and drives the folded chip's
  merge confirm (open, then Esc).
- **How Admiral's messages arrive** — PR watch and the watchdog go through
  `SessionManager.deliver`: a tab launched with Settings → Sessions "Messages from Admiral" on
  (default) carries `crossSessionInbound: "accept"` in its `--settings` file
  (`AgentSession.acceptsPeerMessages`), and gets the message on claude's messaging socket — never
  typed over a half-written prompt. Any other tab, or a socket that is missing or refuses, is typed
  into. Without `accept`, claude **holds** a socket message to a `bypassPermissions` session
  ("Held peer message — not delivered") — probed on 2.1.286, both ways.
- **Watchdog reminder** — while a tab's watchdog is armed, `WatchdogService` mirrors the trigger to
  `sessions/<token>/watchdog.json`; the Stop hook (`WatchdogReminder`) then blocks once per user
  prompt asking the session to report `done` via `set_structured_output` if the work is finished.
  It ranks last: a pending probe, then the goal review, take the Stop first.
- **Chat view** (default for claude tabs; ⌘J swaps to the terminal — only the terminal region
  swaps, the status bar stays). Its timeline (`ChatHistory`) merges two sources. **The
  transcript** supplies the conversation: every prompt, every agent message (mid-turn
  narration as well as the answer), and notices for hook feedback, API errors, slash
  commands and their output, interrupts, compactions, and task notifications. On a Claude
  (PTY) tab it also gives each turn's tokens: at each `system`/`turn_duration` line a `.usage`
  row sums the turn's assistant messages since its prompt, once per `message.id`, grouped by
  `message.model` (`ClaudeTranscriptUsage.Turn`); a turn whose prompt is not in the read makes
  none, never a partial sum. Its context (the status bar chip, in Chat and terminal view alike) is
  the last main-thread request's `input + cache read + cache creation` with size unknown (a dashed
  ring with no fill, no compact warning), read by the tick's `TranscriptBackgroundFolder` from the
  appended bytes (`refreshBackgroundWork`, selected tab, and once more on selection). A side-model
  request (another model under 10% of the last reading, `ClaudeTranscriptUsage.replaces`) is not a
  reading, unless the next one is on that model too (`ContextTracker`: a `/model` switch). Subagent lines (`isSidechain`) never count. Hook feedback
  and an ACP agent's hook notices (claude-agent-acp's informational `agent_message_chunk`,
  mirrored as an `attachment` line marked `admiralNotice`, `ChatHistory.noticeField`; never
  merged into the reply or the Stop text) are `ChatItem.hook`: activity, like tool calls.
  Settings → Chat "Show tool calls in the conversation" (default on, profile-aware
  `admiral.chat.showToolCalls`, decided only in `ChatRows`) folds each run into one "n tool
  calls" row. The **Activity** panel (⇧⌘A, beside Footprint, tabs only) lists every call in the
  transcript with status, duration and output, plus every hook notice, for PTY and ACP tabs alike
  (`ChatActivity` via `SessionManager.activity`, read only while open and when the transcript
  changed). On an ACP tab with AIR a subagent is one synthetic `Agent` call there (and a Chat tool
  card), which the mirror writes from `subagent_spawned` / `subagent_state_update`; the subagent's
  own calls are not in the mirror, so not in Activity or Chat — they are its background row's
  activity, gone when the row goes. A question with several parts opens the one-at-a-time overlay (`AskOverlay`,
  `AskDraft.usesOverlay`). Cancel replies `cancel` to the oldest ACP elicitation, or closes a
  PTY card without typing. Answers are recorded on the card through a ledger `.answered`
  written **before** the driver call. The **background strip** above the
  composer (`BackgroundStrip`) lists the tab's subagents and background commands from
  `AgentSession.backgroundWork`: a PTY tab's from its transcript (`TranscriptBackgroundFolder`:
  first read the last 4 MB, then appended bytes, reset on shrink/replace; `refreshBackgroundWork`
  on the tick), an ACP tab's from claude-agent-acp's `_meta.claudeCode` (`AcpUpdate.claudeTool`,
  `AcpBackgroundTracker`), plus the AIR lifecycle updates Admiral asks for at initialize:
  `subagent_*` / `async_task_*` start and end rows, and a subagent's own session id carries its
  calls (`onChildUpdate` → `applyChild`: its activity and the tab's `lastActivityAt`, so the idle
  reaper keeps a scratch tab while it works; never the mirror or timeline; its edits and git writes
  still reach PostToolUse through `onChildToolCall`, never a turn hook; a `session/load` replay's
  child updates are dropped).
  It shows only what was reported: tokens at a PTY subagent's end, never on ACP; an ACP
  background task's end is never inferred (the wake turn's `runId` names no task), so without
  AIR those rows say "started … ago". Every running ACP row, AIR's included, can be dismissed
  (`BackgroundItem.dismissable`, `BackgroundWork.canDismiss`, `backgroundDismissed`). Ended rows
  linger 8 s (`BackgroundWork`, `needsClock`). A row opens its activity
  (`SessionManager.backgroundActivity`). **The chat
  ledger**, `<base>/chat/<session_id>.jsonl`, adds only what the transcript can't say:
  AskUserQuestion-mirror questions, permission prompts, and which prompts Admiral typed. Its
  Stop replies are recorded but never shown, because the transcript holds them too (a test
  guards against double-showing). The ledger is keyed by claude's session id like goals,
  because `ADMIRAL_SESSION` changes every launch. The live window is the newest page, read
  from the transcript's tail **by bytes** with exact line ids (`ChatHistory+Tail.swift`; a
  per-path line-count cache, dropped when the file moves), and only when a `ChatStamp`
  (transcript, ledger, anchor) changed since the last read; the timeline sorts on dates parsed
  once per event. The column is an **AppKit table** (`ChatListView`, App): a single-column
  `NSTableView` with views only for the rows on screen, reused as the reader scrolls, each cell an
  `NSHostingView` holding the row's own SwiftUI view (so rows look and act as before; a cell gets
  the Chat view's environment handed down, `ChatListRender`, since a hosting view inherits none).
  Its rows are flat, from Core (`ChatList.rows`: header, empty state, day dividers, timeline rows,
  an opened run's items, Working, the bottom margin; the 18/4 pt spacing is each row's `gap`), and a
  change is inserts/removals/reloads by id (`ChatList.diff`), never a reload of the list. Heights are
  measured once per row content and column width + row options (`ChatListHeights`), offscreen at the
  column's width: rows near the view at once, the rest a few ms per turn of the loop; until then a
  row stands at an estimate (or its old height), and a cell whose content changes size inside itself
  (a tool card opened) reports it. The reader's place is kept by anchor (`ChatList.Anchor`: the rows in
  view, nearest the middle first, with their offsets, put back on the first still shown after any
  change — a page prepended, a row measured; on a prepend the estimated rows above it are measured
  first); a
  reader at the bottom (within 40 pt) stays there through every change, the viewport's own included.
  No hover while a scroll gesture runs (`ChatListScrolling`; opened again at a click in the chat,
  before it is dispatched, and after half a second without movement). Through a width change (a
  live resize, the sidebar sliding) the heights are kept and the cells on screen report theirs; the
  heights' key moves once the width holds for 0.3 s or the live resize ends. **Unverified:**
  VoiceOver reading and Tab focus moving across cells (each a hosting view of its own) have had no
  manual pass yet. An open question card's draft lives in
  `ChatRowChoices.askDrafts`, beside the other row choices (a tool card opened, a full diff, turn
  tokens, a table's offset), so a reused cell comes back as it was. A selection inside a row is lost
  once the row scrolls off and its cell is reused. `ADMIRAL_CHAT_TABLE=off` brings back the old
  SwiftUI column: an eager stack whose rows far from the reader are clear spacers of their measured
  height (`ChatWindow`, `WindowedRow`, `ChatTimeline.alwaysDrawn`; `ADMIRAL_CHAT_WINDOWING=off`
  draws every row there) with its own prepend restore. Older pages load on scroll-up. Once history is paged in, the live window is
  **anchored** (`setChatAnchor`) to the loaded history so no message falls between them, and
  `ChatHistory.merged(history:live:)` joins the two; once the reader has been back at the bottom
  for 15 s `ChatHistory.shouldDropHistory` drops the paged-in history and the newest page is read
  again (heights stay known, so a page paged in again needs no re-measure; the older page is read
  1.5 screens before the top, `ChatList.nearTop`). **Clear Chat** (⌘K) hides this tab's conversation without touching the agent: a
  ledger `cleared` event, and Chat cuts at the later of it and the mirror's `/clear` marker.
  A message, once shown, never changes. A code span that is exactly an http(s) URL is a link (`ChatLinks.codeSpanURL`),
  wide tables and code blocks scroll sideways on an overlay scroller whatever the system's style
  (`overlayHorizontalScroller`: no layout space, so no late height change), a wide table fading
  at its cut edge (cells wrap at 360 pt; cells, like all agent text, are selectable —
  `-probeChatSelection`), and any agent message expands into its own window (`ExpandedMessage`).
  Settings → Appearance "Use the full window width" (`ChatFullWidth`, `admiral.chat.fullWidth`,
  environment `\.chatFullWidth`) lifts the reading-column cap. An ACP elicitation's `message` is always the
  question (asked once, even for a multi-field form); each field's description sits under it,
  and an answered card shows the whole question. The composer **types** into the PTY (`SessionManager.sendTyped`): it never uses a
  bracketed paste, because claude wraps a paste in `<pasted_content>` and treats it as
  untrusted, and newlines go as LF (Ctrl+J). `\`+CR left a literal backslash in longer
  messages. An unsent message is kept per tab (`ComposerDrafts` on `AppModel`, in memory, not
  observable) because the Chat view is rebuilt per tab. **AskUserQuestion**: while the tab shows Chat
  (`<base>/chat/<sid>.mode`, absent = chat), the `PreToolUse` hook denies the built-in and
  points the model at the bridge's same-schema `AskUserQuestion` mirror. The mirror records
  the questions and returns at once, and the card types the answers back as the next prompt.
  `SessionManager.inject` marks what Admiral types, so those prompts show as Admiral's.
  `-probeChat <cwd> -probeChatProof <file>` proves all of it against a real claude (run it
  isolated).
- **Schedules** — `SchedulerService` (Core) on the 1 s tick: a due cron opens a NEW tab named
  exactly after the schedule (`StationName` rule; scratch by default; a claude model by its CLI
  alias — sonnet/haiku/opus/fable, opus by default — plus an optional effort level and output
  schema, each passed to the run's `claude` as `--model`/`--effort`; optional CC Switch custom
  model) and types its prompt through `TabRun`, the run lifecycle it shares with the
  Anthropic endpoint. `<base>/schedules/<id>.json` per schedule; `<id>/runs.jsonl` is only an
  index pointing at each run's claude session — what a run did is that session. Missed fires run
  once, late; a run still going makes the next skip. Only the instance holding
  `schedules/.lock` (`SchedulerLock`) runs them. Driven by the `schedule_*` bridge tools and the
  Schedules sheet. A schedule runs on Claude Code or on a configured ACP agent, kept by **id**
  (`Schedule.agentID`), so a rename keeps it; Settings → Agents refuses to delete an agent a
  schedule names. Each run's target is one `ScheduleRunTarget`, decided in `SchedulerService.start`:
  claude with `--model`/`--effort`/custom model, or an agent (`commissionACP`, its starting
  options; none of claude's flags). An agent schedule's folder is the agent's path, checked on the
  Mac only for a This Mac agent; a schema run on an agent needs the session bridge. The run line
  records `agent`; its transcript is then the mirror, not claude's, decided once in
  `SchedulerService.transcriptPath(of:…)`. `schedule_set` takes `agent`; ACP tabs may call
  `schedule_*`, but may only set/run/delete schedules on **their own** agent (the same-agent rule,
  as for the bridge's ACP commission); list/history are unrestricted, PTY callers choose freely.
  The sidebar row's line comes from `AppModel.scheduleOverviews`, refreshed on the app tick (5 s)
  and when the sheet closes — never a per-view timer.
- **ACP agents** — Settings → Agents (`AcpAgentStore`, `admiral.acpAgents.v1`) lists agents
  reached over the Agent Client Protocol: a launch command (`npx -y <agent-package>@<version>`,
  or one that enters another environment first) and **where it runs** (`AcpWorkspace`, "Runs
  on"). **This Mac**: `cwd` is a Mac path, git/gh run directly (`LocalCommandRunner`, PATH
  resolved per run), bridge URL fixed at `http://127.0.0.1:4142`. **Elsewhere** (a container,
  a VM, an SSH host): an explicit **Exec** prefix runs one command next to the agent
  (`ExecCommandRunner`, bounded; none = git/branch/touched repos/PR watch off) and a **Bridge
  URL** says how that place reaches the Mac. Nothing in the form assumes docker; a legacy agent
  is migrated on decode. **Starting options** are the agent's own config options
  (`defaultConfigOptions`), picked in Settings from `AcpOptionCatalogStore` (what the agent last
  advertised, saved at each session start) — there is no default *mode* field. They apply only
  to a **new** session (never a load/resume); an option or value the agent does not offer is
  skipped and logged. Settings → Agents "New tabs open on" is the ⌘T default (Claude Code on
  this Mac, or one agent). `commissionACP` opens a **Chat-only** tab on one: `AcpSessionController`
  runs the handshake, the turn, the client-side queue/steering, and holds the agent's
  permission and elicitation requests as Chat cards (never auto-approved). An accepted input
  is certain to go out (`acceptanceIsDelivery`), so `TabRun` never retypes into an ACP tab.
  Agents write no transcript Admiral can read, so `TranscriptMirror` writes a claude-shaped
  **mirror** at `<base>/acp/<sid>.jsonl` (traffic log beside it, `<sid>.log`, bearer masked);
  Chat, TabRun and the Anthropic endpoint read that like any transcript. A `usage_update`
  carrying `cost` (`queryFinished`) flushes the mirror, so a turn the agent started itself
  shows.
  Every `usage_update` is also `AcpUpdate.usage`: the tab's `contextUsage`, stamped `asOf` on arrival
  (a replay's has none: `.distantPast`, and its hover says no "as of"). The same numbers publish
  again only once the stored time is a minute old (`SessionManager.contextIsCurrent`). A completed
  `compaction_update` stamps `lastCompactionAt` (a replay's never). The status bar shows it as a **context chip** among the left chips, after the checklist
  (`StatusBarFit.Role.context`: whole or its icon alone, never a cut number): a ring filled to
  used/size and `230k / 1M`; ring and text amber, and the ring heavier, when ≤ Settings → Chat's %
  of the window is left (`ContextUsage.warns`: never for a reading older than the last compaction,
  never for a stopped tab), dimmed (`Theme.staleText`) once the agent has stopped. Chip, sidebar
  mark and hover all read one `ContextUsage.Display` (`AppModel.contextDisplay`, where "running"
  is decided once), so they cannot disagree. The percent and the rest are only in its hover
  (`ContextUsage.hoverText`, also its accessibility label and the sidebar's tooltip; times via
  `ContextUsage.timeLabel`; "compacted 13:05" for 10 min after a compaction, "the agent isn't
  running" / "claude isn't running" once it is gone). The sidebar marks near-compact tabs with the
  same ring, small and amber (`CompactGlyph`, `ChatUsageSettings`). And, when the agent passes on a rate-limit event, its weekly window
  (`AcpRateLimit.weekly`, 0–1 on the wire) as `SessionManager.agentUsage[agentName]`, which the
  status bar's usage pills show on every tab on that agent (`AppModel.usageReading(for:)`; a replay's
  reading is ignored). The agent passes a reading on only when Claude Code emits a rate-limit event,
  which can be rare, and nothing re-polls it, so the pills **hide** once it is stale
  (`UsageMonitor.staleAfter`) — unlike a profile's, which goes unknown. Each prompt result's `_meta.quota`
  becomes a mirror line
  (`ChatHistory.turnUsageField`) that Chat shows under the reply (`ChatItem.usage`; Off in
  Settings → Chat drops it in `ChatRows`). Its totals are the **sum of the turn's per-model rows**
  (`_meta.quota.model_usage`, per turn); `token_count` is only the last query's context, so it is the
  fallback when there are no rows. A Claude (PTY) tab gets both from its own transcript (below).
  A tool result there
  carries a claude-shaped `toolUseResult` (an edit's `filePath/oldString/newString/type`, a
  command's `stdout`). A `/command` prompt (`AcpSlashCommand`) goes out bare — no goals
  reminder, never as a steer — and is mirrored as claude writes one, so Chat shows it as a
  command; a `/clear` that ended normally writes a marker (`ChatHistory.clearedField`) and Chat
  shows nothing older; a compaction shows when it completes or fails. The composer pieces are **ACP tabs only**: option chips
  (`acpConfigOptions` — mode, model, … — set on the agent, a refusal shown above the text), the
  `/` menu (`acpCommands`, `SlashCommandPicker`; a command's `input.hint` after it), and the `@`
  menu (`FileMentionPicker` over `SessionManager.acpFiles` — `git ls-files -z` through the tab's
  runner, cached 30 s), whose picks go out as `resource_link` blocks beside the typed text. So
  are **tool cards** (`ChatItem.tool`): a row per call that opens on its output (last lines,
  bounded) or its diff (`LineDiff`); a PTY tab's Chat never shows them (its calls are in Activity). A running command's
  output streams into `AgentSession.acpLiveOutput` (last 8 KB, published once per window) and
  its tail shows under Working…. A tab is found by its agent's **name**, so rename and delete
  are refused while a tab is open on it.
- **Session bridge listener (:4142)** — an ACP agent cannot use the bridge relay's Unix socket
  (it may not even share the filesystem), so `POST /mcp/session` on 127.0.0.1:4142
  (`SessionMCPEndpoint`) serves the session tools. Agents are told `mcpCallbackURL`: always
  `http://127.0.0.1:4142` for This Mac; for Elsewhere, the Bridge URL (e.g.
  `http://host.docker.internal:4142` from Docker, or a reverse tunnel for an SSH host).
  It runs only while an agent is configured (`SessionBridgePolicy`), never falls back to
  another port, and is **token-gated**: `Bearer <tab token>`, valid only while it names a live
  ACP tab, always `.session(token)` (no operator tools). A request carrying `Origin` is refused
  before the token is read. No Host allowlist (a container's Host is
  `host.docker.internal`) — the token is the gate. The API server on :4141 is untouched.
- **Transcript** — `TranscriptLocator` resolves the `.jsonl` (ported from the bridge's
  `ResolvePath`/`EncodeProjectDir`); `TranscriptParser`/`TranscriptStore` parse it.
- **Terminal** — `TerminalHost` protocol (Core) + `SwiftTermHost` (App, real PTY).
  **Shift+Enter → newline:** claude's TUI needs the kitty keyboard protocol to tell
  Shift+Return from Return, but it isn't active in SwiftTerm here, so AppKit collapses
  both into `insertNewline:` and the prompt submits. `SwiftTermHost` installs a local
  `NSEvent` keyDown monitor that, when a terminal is first responder, intercepts
  Shift+Return and sends `\`+Enter (the backslash-continuation claude treats as a
  newline), consuming the event. SwiftTerm's `keyDown` is non-`open`, so it's a monitor,
  not a subclass. (Diagnosed: not the launch/focus/accessibility — works in iTerm2,
  whose emulator negotiates the protocol.)
- **UI** — `AppModel` wires it all and forwards the `SessionManager`'s `ObservableObject`
  changes — through `managerForward` (`PublishThrottle`, Core): at most ten a second, except at
  once for a tab picked, opened or closed and for the reader's own key or click (`handlingInput`),
  since each forwarded change re-lays out the window's whole SwiftUI root; `RootView` (titlebar header + sidebar + detail), `SidebarView`, `DetailView`.
  `Theme` centralizes colors (one `surface` color for header/sidebar/content/terminal so
  the blacks match; dark = Warp `#181818`).
  Holding ⌘ alone ~0.5 s shows the ⌘1–⌘9 numbers: `CommandHold` (Core) is the state machine,
  `CommandHoldMonitor` the local monitor, which only watches and returns every event. The number
  comes from the full `sidebarItems` (`SidebarOrder.shortcutNumber`, `shortcutCount` = 9, shared with ⌘1–9).
  Settings → Appearance "Sidebar position" (Left/Right) lays the window out from `WindowLayout`, decided
  once: panes left to right, which pane each toolbar end toggles, which way popovers open.
  The accent (default Violet; System and 8 fixed colours) is **one environment value**, `accentStyle`
  (`AccentStyle`, applied with `.admiralAccent` at each window root and as `.tint`). Never a static: a view
  that observes no model keeps a static colour after a change. `AccentTokens` (Core) derives the label
  colour, chip and prompt tints, and pushes any colour to 4.5:1 text contrast in both themes; accent-filled
  buttons use `AccentProminentButtonStyle` so their label takes the accent's on-colour. Avatars use
  `Theme.avatarDefault`, not the accent; sidebar selection stays neutral.
- **Persistence** — appearance + open sessions + theme + collapse state → app `UserDefaults`; sidebar
  position and accent go to the profile-aware store (`admiral.appearance.sidebarPosition`,
  `admiral.appearance.accent`). Open sessions keep their saved order — `upsert` replaces in place.

## Conventions

- Keep logic in `AdmiralCore` so it's covered by fast `swift test`. UI-only code lives in `App`.
- New session kind = a new `AgentType` value, not new branches (e.g. `bashAgentType` in
  `AppModel` launches `zsh -il`; the `--session-id` placeholder in an agent's `defaultArgs`
  is what makes a session *managed*).
- Adding a keyboard shortcut: add the key string to `Shortcuts` (ShortcutsHelp.swift), bind it
  in `AdmiralCommands` (AdmiralApp.swift), AND add a `PaletteCommand` row to
  `CommandPalette.commands` so it shows in the ⌘/ palette (which doubles as the shortcuts
  cheat sheet). Forgetting the palette row is an easy miss.
- When you change `SessionManager`/stores, add a fast unit test (they're ~ms).
- A new background-work field: add it to `BackgroundItem` and to BOTH producers
  (`TranscriptBackgroundFolder`, `AcpBackgroundTracker`).
- New governance rule = a new Python rule in `hookd` (`src/hookd/hooks/rules/`), not
  anything in this repo. Assert the **exact** message string in its test; it is shown in the
  Claude Code UI.
- New accent use → read `@Environment(\.accentStyle)`; `Theme` has no accent.
- Never add an external dependency to `AdmiralCore`. `admiral/Package.resolved` must not exist.
- **Mutation-test anything guarding a silent failure** (the Stop tripwire's wire JSON, the
  atomic-append touched log). A golden that cannot fail is worse than no golden — and verify the
  mutation actually *compiled*, because a build failure produces no test output and looks
  exactly like a pass.

## UI quality — professional, never "it works"

Every screen ships at the polish of macOS System Settings. The maintainer rejects UI that only puts the
controls on the page. A Settings pane that stacks a text field over a checkbox and a few
buttons is not done.

- **Shape:** a list of the things on the left or top, and a detail panel for the selected one.
  Group rows in bordered, inset lists with dividers and `+`/`−` controls in the list footer,
  as System Settings does. Don't stack loose cards.
- **State, not just knobs:** show what is true right now. That means who an account is signed
  in as, how many folders a rule allows, and whether something is on. Every list needs an
  empty state that says what to do next.
- **Hierarchy:** one title per panel, labelled rows with values aligned in a column, secondary
  text in `Theme.secondaryText`, and monospaced type only for paths and commands. Put
  destructive actions last, behind a confirmation (`ConfirmDeleteSheet`).
- **Reuse before inventing:** `SettingsCard`, `sheetCard()`, `ConfirmDeleteSheet`,
  `Theme.rowSelection`/`chipBackground`, and the Agents pane's list-plus-form are the house
  style.
- **Every entry point:** a new per-tab option appears wherever a tab is made. That covers the
  New form (always visible, defaulted, not hidden until data exists), schedules, MCP
  `commission`, restore, reload and fork.
- **Look before you say done:** render every new or changed surface with a probe, in dark and
  light, and open the PNGs. Fix spacing, alignment and truncation before you report.
- **Always run `build-review-fix`:** every change to the App's UI goes through the
  `.claude/workflows/build-review-fix.js` workflow before it is called done or released. Asking
  for a UI change is the opt-in to run it. It builds the change, renders every affected area
  with the isolated probes, and loops a UX reviewer, a flow reviewer and an engineering reviewer
  with a fixer until all three approve. Run it in a worktree and push only after it approves:
  `Workflow({name: "build-review-fix", args: {worktree: "<abs path>", task: "<the change>",
  areas: [<the areas it touches>]}})`. Omit `task` to audit the whole app. A run that ends
  unapproved is not done: report what is still open.

## Code design review (practice)

Before opening a PR, run a **design-quality pass** over the diff (not the whole repo),
using the `/code-design-review` skill. It's distinct
from correctness review and generic cleanup, and it reviews **only** branching & decision
placement today — other design concerns are out of scope unless the skill grows a rubric.

**Core principle — the goal is NOT fewer `if`s.** It's (1) each decision made *exactly
once*, and (2) a *smaller reachable state space*. Forks breed bugs by multiplying states
and by decision drift (the same question re-asked at N sites that then diverge). Deleting
a branch only counts if it removes a decision site or shrinks the state space.

**Classify each conditional before treating it** (most over-firing comes from skipping
this). Swift-flavored taxonomy:

| Smell | Looks like (Swift) | Fix | Fire only when |
|---|---|---|---|
| Boundary guard | `guard` / fail-fast at entry | **KEEP** (hoist earlier, fold into one source of truth) | never a smell |
| Optionality fork | `if let x` on a *collaborator* repeated | Null Object chosen once at construction | same optional checked at **≥2 sites** |
| Mode/type discriminator | same `switch agentType` / `status ==` / bool branched around | decide once at the edge — a value (`AgentType`), dispatch dict, or strategy | same discriminator at **≥2 sites** |
| Untyped contract parse | a result re-interpreted through fallback layers | parse don't validate: type the producer (struct/`Result`/enum); consumers collapse | producer in scope (else name it as the out-of-scope root cause) |
| Capability sniffing | `as?`/`responds(to:)`/`is` repeated to pick behavior | normalize once at the adapter/registration point | same sniff at ≥2 sites, or any sniff in a loop |
| Flag argument | `Bool` param forking a function internally | split into two functions | one site suffices |
| Error-path fork | the same error re-checked along a flow | throw at the boundary, or one typed `Result` checked once | same error re-checked downstream |

**The ladder — smallest tool wins:** guard clause → merged expression → extracted helper →
dispatch dict → Null Object → config-object/strategy → protocol/enum hierarchy. Pick the
*lightest* rung that consolidates the sites; a Strategy where a frozen struct of values
suffices adds a concept while consolidating nothing.

**Must NOT "fix" (leave them):**
- A **single-site** `switch`/`is` over a closed set (one location). If silent fall-through
  is a hazard, add an `default:` that errors — that's correctness, not a pattern. "A 4th
  case will be easy later" is speculative; fire on the *second* site, not the hypothetical.
- **Boundary guards** — one upstream guard deletes N downstream defensive forks.
- **Documented defense-in-depth / security re-checks** (a comment says it's deliberate).
- Don't cosmetically polish identical branch bodies that are really an **untyped contract**
  — name the missing type instead.

**Every finding carries:** the *sites* (functions/lines), *fork accounting* (decision
sites / reachable states before → after — if it doesn't drop, the finding dies), and the
*cost* (the new concept the reader must learn). End with a **"Kept (deliberate)"** list of
the guards / single-site dispatches / documented re-checks you classified and left alone.

This codebase already leans on the antidotes: `AgentType` is a *value* (new session kind =
new value, not new branches); the PTY is one `TerminalHost` protocol. Keep new code in
that shape.

## docs

- [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md) — components, data flow, persistence.
- [docs/releasing.md](docs/releasing.md) — releases made by hand with `scripts/release-local.sh`: version
  from commit types, build number from the commit count, signed + notarized DMG.
- [docs/bridge-reconciliation.md](docs/bridge-reconciliation.md) — what Admiral reuses
  from / shares with the iTerm2 bridge, and where it diverges.
