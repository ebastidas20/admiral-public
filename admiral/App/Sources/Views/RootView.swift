import SwiftUI
import AppKit
import UniformTypeIdentifiers
import AdmiralCore

enum ViewMode: String, CaseIterable { case transcript, terminal }

struct RootView: View {
    @Environment(\.accentStyle) private var accentStyle
    @EnvironmentObject var model: AppModel

    private var activeTitle: String {
        model.selectedGroup?.name ?? model.sessions.selectedSession?.displayTitle ?? "Admiral"
    }

    private var themeIcon: String {
        switch model.themeMode {
        case .auto: "circle.lefthalf.filled"
        case .light: "sun.max"
        case .dark: "moon"
        }
    }

    /// One pane of the window. Its place comes from `WindowLayout`; a pane keeps its identity
    /// when the sidebar changes side, so nothing in it is rebuilt.
    @ViewBuilder private func paneView(_ pane: WindowLayout.Pane) -> some View {
        switch pane {
        case .sidebar: SidebarView().frame(width: model.sidebarCollapsed ? 56 : 232)
        case .detail: DetailView().frame(maxWidth: .infinity, maxHeight: .infinity)
        case .activity: ActivityPanel()
        case .footprint: TouchedReposPanel()
        }
    }

    /// The toolbar button for the side pane at one end of the window (`WindowLayout.leadingToggle`
    /// / `trailingToggle`): the sidebar or Footprint.
    @ViewBuilder private func paneToggle(_ pane: WindowLayout.Pane) -> some View {
        let icon = model.windowLayout.toggleIcon(pane)
        switch pane {
        case .sidebar:
            Button { model.sidebarCollapsed.toggle() } label: { Image(systemName: icon) }
                .help("\(model.sidebarCollapsed ? "Expand" : "Collapse") Sidebar (\(Shortcuts.toggleSidebar))")
                .accessibilityIdentifier("toggle-sidebar")
        case .footprint:
            Button { model.showTouchedReposPanel.toggle() } label: { Image(systemName: icon) }
                .help("\(model.showTouchedReposPanel ? "Hide" : "Show") Footprint (\(Shortcuts.toggleRepos))")
                .accessibilityIdentifier("toggle-repos")
        case .detail, .activity:
            EmptyView()   // never an end toggle
        }
    }

    var body: some View {
        NavigationStack {
            // Header is the real window titlebar (full width, on top); the panes sit below it
            // (HHHH / LRRR, or RRRL with the sidebar on the right).
            HStack(spacing: 0) {
                let panes = model.windowLayout.panes(
                    activity: model.showActivityPanel && model.selectedGroup == nil
                        && model.sessions.selectedSession != nil,
                    footprint: model.showTouchedReposPanel)
                ForEach(Array(panes.enumerated()), id: \.element) { index, pane in
                    if index > 0 { FadingTopDivider() }
                    paneView(pane)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            // Panes draw below the header only — a scrolled chat would otherwise show through it.
            .clipped()
            // The header's color: one fill reaching up under the (hidden) toolbar background.
            // It must not take clicks — SwiftUI subtracts anything hit-testable under the
            // titlebar from the window's drag region, and with that region empty, dragging the
            // header never moves the window. A `.toolbarBackground` color counts as hit-testable
            // too, which is why the toolbar's own background stays hidden (and why the panes'
            // fills stop at the header — see `paneBackground`).
            .background { Theme.surface.ignoresSafeArea().allowsHitTesting(false) }
            .toolbar {
                ToolbarItem(placement: .navigation) {
                    paneToggle(model.windowLayout.leadingToggle)
                }
                ToolbarItem(placement: .primaryAction) {
                    if model.config.features.chatView, model.selectedGroup == nil,
                       // Not on an ACP tab: Chat is all it has.
                       let session = model.sessions.selectedSession, model.selectedCanToggleView {
                        Picker("View", selection: Binding(
                            get: { model.viewMode(for: session) },
                            set: { model.setViewMode($0, for: session) }
                        )) {
                            Text("Chat").tag(ChatLedger.Mode.chat)
                            Text("Terminal").tag(ChatLedger.Mode.terminal)
                        }
                        .pickerStyle(.segmented)
                        .help("Chat or Terminal (\(Shortcuts.toggleChat))")
                        .accessibilityIdentifier("view-mode")
                    }
                }
                ToolbarItem(placement: .primaryAction) {
                    CoffeeToolbarButton()
                }
                ToolbarItem(placement: .primaryAction) {
                    Button { model.cycleTheme() } label: {
                        Image(systemName: themeIcon)
                    }
                    .help("Appearance: \(model.themeMode.rawValue) (\(Shortcuts.cycleAppearance))")
                    .accessibilityIdentifier("toggle-theme")
                }
                ToolbarItem(placement: .primaryAction) {
                    Button { model.showActivityPanel.toggle() } label: {
                        Image(systemName: "list.bullet.rectangle")
                    }
                    .disabled(model.selectedGroup != nil) // the panel renders for a tab only
                    .help("\(model.showActivityPanel ? "Hide" : "Show") Activity (\(Shortcuts.toggleActivity))")
                    .accessibilityIdentifier("toggle-activity")
                }
                ToolbarItem(placement: .primaryAction) {
                    paneToggle(model.windowLayout.trailingToggle)
                }
            }
            .navigationTitle(activeTitle)
            .toolbarBackgroundVisibility(.hidden, for: .windowToolbar)
        }
        // The Stealth flag changes dark colors without changing the color scheme, so SwiftUI
        // won't re-resolve them on its own. Inside the sheets so flipping it keeps Settings open.
        .id(model.config.features.stealthTheme)
        .preferredColorScheme(model.preferredColorScheme)
        .sheet(isPresented: $model.showCommandPalette) { CommandPalette() }
        .sheet(isPresented: $model.showNewTerminal) { NewTerminalForm() }
        .sheet(isPresented: $model.showSettings) { SettingsWindow() }
        .sheet(isPresented: $model.showSchedules) { SchedulesWindow() }
        .sheet(item: $model.newGroupSheet) { request in NewGroupSheet(request: request) }
        .sheet(item: $model.acpLogSession) { session in
            if let url = model.acpLogURL(for: session) { AcpLogView(title: session.displayTitle, url: url) }
        }
        .admiralAccent(model.accentStyle)
    }
}

/// Keep-awake toggle (caffeinate -u). Inactive: a plain cup, same as the neighbouring toolbar
/// buttons. Active: the cup fills and its lines become a slowly-flowing rainbow with a soft
/// glow — an unmistakable "I'm holding the Mac awake" cue.
private struct CoffeeToolbarButton: View {
    @Environment(\.accentStyle) private var accentStyle
    @EnvironmentObject var model: AppModel
    private let rainbow = AngularGradient(
        colors: [.red, .orange, .yellow, .green, .blue, .purple, .red], center: .center)

    var body: some View {
        Button { model.toggleKeepAwake() } label: { icon }
            .help(model.keepAwake ? "Keep awake: on — the display won't sleep and the Mac stays user-active. Click to turn off."
                                  : "Keep awake — prevent the Mac from sleeping (caffeinate -u)")
            .accessibilityIdentifier("toggle-keep-awake")
    }

    @ViewBuilder private var icon: some View {
        if model.keepAwake {
            // Hue from the clock: a repeating implicit animation also captures the toolbar's
            // launch layout, and the icon then loops in from the corner of its platter.
            TimelineView(.animation(minimumInterval: 1.0 / 30)) { context in
                Image(systemName: "cup.and.saucer.fill")
                    .foregroundStyle(rainbow)
                    .hueRotation(.degrees(
                        context.date.timeIntervalSinceReferenceDate
                            .truncatingRemainder(dividingBy: 4) / 4 * 360))
                    .shadow(color: accentStyle.color.opacity(0.55), radius: 4)
            }
        } else {
            Image(systemName: "cup.and.saucer")
        }
    }
}

/// The sidebar/detail separator as a vertical hairline whose top fades to transparent,
/// so the line softly emerges below the titlebar instead of starting with a hard edge.
struct FadingTopDivider: View {
    var fadeHeight: CGFloat = 20

    var body: some View {
        GeometryReader { geo in
            let loc = geo.size.height > 0 ? min(fadeHeight / geo.size.height, 1) : 0
            Rectangle()
                .fill(Color(nsColor: .separatorColor))
                .mask(
                    LinearGradient(
                        stops: [
                            .init(color: .clear, location: 0),
                            .init(color: .black, location: loc),
                            .init(color: .black, location: 1),
                        ],
                        startPoint: .top, endPoint: .bottom
                    )
                )
        }
        .frame(width: 1)
    }
}

struct EmptyDetail: View {
    @Environment(\.accentStyle) private var accentStyle
    @EnvironmentObject var model: AppModel
    var body: some View {
        VStack(spacing: 14) {
            Image(systemName: "sailboat.fill")
                .font(.system(size: 42))
                .foregroundStyle(accentStyle.color)
            Text("No session selected")
                .font(.system(size: 16, weight: .semibold))
            Text("Commission a session to begin.")
                .font(.system(size: 13))
                .foregroundStyle(Theme.secondaryText)
            Button {
                model.requestCommission()
            } label: {
                Label("Commission session", systemImage: "plus")
            }
            .buttonStyle(.borderedProminent)
            .accessibilityIdentifier("commission-button")
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .paneBackground(Theme.contentBackground)
    }
}

extension View {
    /// A pane's fill, kept below the header. A plain `.background(color)` extends up into the
    /// titlebar and is hit-testable there, which empties the window's drag region (see
    /// RootView) — the header then looks fine but no longer drags the window.
    func paneBackground(_ color: Color) -> some View {
        background(color, ignoresSafeAreaEdges: [])
    }
}

extension WindowLayout {
    /// A side pane's toggle icon (toolbar and ⌘/ palette): the panel drawn on the side it sits.
    func toggleIcon(_ pane: Pane) -> String { side(of: pane) == .left ? "sidebar.left" : "sidebar.right" }
    /// Where the sidebar's popovers open: toward the detail.
    var sidebarPopoverEdge: Edge { sidebarSide == .left ? .trailing : .leading }
}
