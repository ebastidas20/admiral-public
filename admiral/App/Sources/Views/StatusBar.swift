import SwiftUI
import AdmiralCore

/// The bottom status bar: cwd · branch · team · todo-count · context. The team chip opens a
/// popover listing the other sessions on that team (excludes this one).
struct StatusBar: View, Equatable {
    let session: AgentSession
    let conversation: Conversation
    /// Other sessions on this session's team (computed by the parent, which has the model).
    var teammates: [AgentSession] = []
    /// Merge-readiness of this session's PR (from the model); nil hides the PR chips.
    var prStatus: PRStatus?
    /// Invoked to merge the PR (after the confirm).
    var onMerge: () -> Void = {}
    /// Drives the merge-confirm popover — owned by the model so the ⇧⌘M command can open it too.
    @Binding var confirmingMerge: Bool
    /// The weekly usage of this tab's Claude profile (`UsageService.reading(for:)`); nil, or a
    /// login with no usage data, shows no usage pills.
    var usage: ProfileUsage? = nil
    /// The tab's context chip (`AppModel.contextChip(for:)`); nil hides it.
    var context: ContextUsage.Display? = nil
    @State private var showingTeam = false
    @Environment(\.statusBarRecorder) private var recorder

    /// What the bar draws. `onMerge` is left out (a new closure on every evaluation of the parent);
    /// the merge confirm's state is compared by value. Drawn through `.equatable()`, the bar — and
    /// its row's measurements — are left alone when the window re-evaluates for another tab.
    ///
    /// Only the fields it draws: a working tab's record changes many times a second (activity, live
    /// output, background rows) and its conversation every time it is re-read, and each re-run
    /// threw away the row's chip measurements (`StatusBarRow.updateCache`).
    static func == (lhs: Self, rhs: Self) -> Bool {
        Drawn(lhs) == Drawn(rhs) && lhs.confirmingMerge == rhs.confirmingMerge
    }

    /// What of its inputs the bar shows.
    private struct Drawn: Equatable {
        let agentType: AgentType, backend: SessionBackend, profile: String?, cwd: String
        let branch: String?, provider: String?, team: String?, plan: PlanModel?
        let teammates: [Teammate], pr: PRStatus?, usage: ProfileUsage?, context: ContextUsage.Display?

        struct Teammate: Equatable { let id: UUID, title: String, status: SessionStatus }

        init(_ bar: StatusBar) {
            agentType = bar.session.agentType; backend = bar.session.backend
            profile = bar.session.claudeProfile; cwd = bar.session.cwd; branch = bar.session.gitBranch
            provider = bar.session.providerName; team = bar.session.teamName; plan = bar.conversation.plan
            teammates = bar.teammates.map { Teammate(id: $0.id, title: $0.displayTitle, status: $0.status) }
            pr = bar.prStatus; usage = bar.usage; context = bar.context
        }
    }

    var body: some View {
        // One line at any width (StatusBarFit): the left chips are cut to about 20 characters,
        // then the right end gives up the pace's words, the percent pill and the PR's status
        // chips in turn, then the left chips are cut further.
        //
        // Redrawn every 30 s so the pace's projection moves between polls. Here, around the whole
        // row, not inside the right end: the row's measurements are kept until its content changes
        // (`StatusBarRow.updateCache`), and a redraw inside one chip would not tell it.
        TimelineView(.periodic(from: .now, by: 30)) { tick in
            StatusBarRow(recorder: recorder) {
                // The Claude account this tab bills, first: tabs on different profiles otherwise
                // look the same. Only where a profile applies — a claude tab on this Mac.
                if session.agentType.isManaged, case .pty = session.backend {
                    chip("person.crop.circle", session.claudeProfile ?? "default", role: "profile")
                        .help(session.claudeProfile.map { "Runs under the Claude profile \u{201C}\($0)\u{201D} (~/.claude-\($0))" }
                              ?? "Runs under the default Claude profile (~/.claude)")
                        .accessibilityIdentifier("status-profile")
                        .layoutValue(key: StatusBarRole.self, value: "profile")
                }
                chip("folder", shortCwd, role: "cwd")
                    .help(session.cwd)
                    .layoutValue(key: StatusBarRole.self, value: "cwd")
                if let branch = session.gitBranch {
                    chip("arrow.triangle.branch", branch, role: "branch")
                        .help(branch)
                        .layoutValue(key: StatusBarRole.self, value: "branch")
                }
                // A tab on a third-party endpoint is otherwise indistinguishable from one on
                // Anthropic. The tag says that it is; hovering names the config.
                // An ACP tab's agent, in the provider's slot (an ACP tab never has a CC Switch one).
                if case let .acp(agentName) = session.backend {
                    chip("shippingbox", agentName)
                        .help("Runs on the ACP agent \u{201C}\(agentName)\u{201D}")
                        .accessibilityIdentifier("status-acp-agent")
                }
                if let providerName = session.providerName {
                    chip("cpu", "Custom Model")
                        .help(providerProvenance(providerName))
                        .accessibilityIdentifier("status-custom-model")
                }
                if let team = session.teamName, !team.isEmpty {
                    Button { showingTeam = true } label: { chip("person.2.fill", team) }
                        .buttonStyle(.plain)
                        .popover(isPresented: $showingTeam, arrowEdge: .top) { teamPopover(team) }
                }
                if let plan = conversation.plan {
                    // A count is never cut: "2/…" would say nothing.
                    let progress = "\(plan.progress.done)/\(plan.progress.total)"
                    chip("list.bullet", progress, role: StatusBarFit.Role.checklist)
                        .help("Checklist: \(plan.progress.done) of \(plan.progress.total) done")
                        .accessibilityIdentifier("status-checklist")
                        .layoutValue(key: StatusBarRole.self, value: StatusBarFit.Role.checklist)
                }
                // The tab's context: a ring filled to the window (ACP), or dashed with no fill (a Claude
                // tab, whose window size is unknown), and the tokens. Whole or its icon alone; the
                // percent and the rest are in the hover. Amber and heavier near auto-compact; dimmed
                // once what runs the tab has stopped (the reading is old).
                if let context {
                    chip(ContextRing(fill: context.context.ringFill, near: context.warns,
                                     tint: context.stale ? Theme.staleText : Theme.secondaryText),
                         context.context.chipText, role: StatusBarFit.Role.context,
                         tint: context.stale ? Theme.staleText : context.warns ? Theme.busyAmberText : nil)
                        .help(context.hover)
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel(context.hover)
                        .accessibilityIdentifier("status-context")
                        .layoutValue(key: StatusBarRole.self, value: StatusBarFit.Role.context)
                }
                // The PR chips, then the weekly pace and percent of this tab's own profile (any
                // login whose usage endpoint reports a week), at the right end. Whether they show
                // is Core's call.
                let shownUsage = usage.flatMap { $0.display(now: tick.date) == .hidden ? nil : $0 }
                if prStatus != nil || shownUsage != nil {
                    StatusBarTrailing(pr: prStatus, usage: shownUsage,
                                      profile: session.claudeProfile ?? ClaudeProfiles.defaultName,
                                      now: tick.date, confirmingMerge: $confirmingMerge, onMerge: onMerge)
                        .layoutValue(key: StatusBarRole.self, value: StatusBarRole.trailing)
                }
            }
        }
        .frame(height: StatusBarRow.height)
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(Theme.contentBackground)
    }

    @ViewBuilder
    private func teamPopover(_ team: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Team \(team)").font(.system(size: 12, weight: .semibold))
            if teammates.isEmpty {
                Text("No other members").font(.system(size: 11)).foregroundStyle(Theme.secondaryText)
            } else {
                ForEach(teammates) { m in
                    HStack(spacing: 6) {
                        Circle().fill(Theme.statusColor(m.status)).frame(width: 6, height: 6)
                        Text(m.displayTitle).font(.system(size: 12)).foregroundStyle(Theme.primaryText)
                    }
                }
            }
        }
        .padding(12)
        .frame(minWidth: 180, alignment: .leading)
    }

    private var shortCwd: String {
        (session.cwd as NSString).abbreviatingWithTildeInPath
    }

    /// Names the CC Switch config this session launched on. Deliberately NOT a catalog
    /// lookup: this is computed on every render, and reading CC Switch's database (which
    /// can mean copying it) per frame to restate an endpoint would be a poor trade.
    private func providerProvenance(_ name: String) -> String {
        "Custom model — \(name)"
    }

    /// A chip on the left with an SF Symbol icon (`chip(_:_:role:tint:)`).
    private func chip(_ icon: String, _ text: String, role: String = StatusBarRole.defaultValue) -> some View {
        chip(Image(systemName: icon).font(.system(size: 10)), text, role: role)
    }

    /// A chip on the left. Short of room it is drawn smaller as `StatusBarFit.shrink` decides for
    /// its role and text: its text cut in the middle down to `cutFloor`, or whole; under that its
    /// icon alone, the value in its tooltip. The checklist never shrinks. `tint` colours its text.
    @ViewBuilder
    private func chip<Icon: View>(_ icon: Icon, _ text: String, role: String, tint: Color? = nil) -> some View {
        let style = tint.map(AnyShapeStyle.init) ?? AnyShapeStyle(Theme.secondaryText)
        let whole = HStack(spacing: 5) {
            icon
            Text(text).font(.system(size: 11)).foregroundStyle(style).lineLimit(1).fixedSize()
        }
        .statusChip()
        let shrink = StatusBarFit.shrink(role: role, text: text)
        if shrink == .never {
            whole
        } else {
            // The first that fits the width the row gives it. The cut form's ideal is its floor,
            // so it is taken at any width from the floor up.
            ViewThatFits(in: .horizontal) {
                whole
                if shrink == .cut {
                    HStack(spacing: 5) {
                        icon
                        Text(text).font(.system(size: 11)).foregroundStyle(style)
                            .lineLimit(1).truncationMode(.middle)
                    }
                    .statusChip()
                    .frame(idealWidth: StatusBarFit.cutFloor)
                }
                HStack(spacing: 0) {
                    icon
                    // Holds the text's line height, so the chip stays as tall as its neighbours.
                    Text(" ").font(.system(size: 11)).frame(width: 0).hidden()
                }
                .statusChip()
            }
        }
    }
}

/// The status bar's right end: the PR chips, then the weekly usage pills. It draws the widest
/// of `StatusBarFit.steps` that fits the room `StatusBarRow` offers it, as of `now` (the bar
/// redraws every 30 s so the pace's projection moves between polls).
struct StatusBarTrailing: View {
    let pr: PRStatus?
    /// The profile's weekly usage; nil draws no pills.
    let usage: ProfileUsage?
    let profile: String
    let now: Date
    @Binding var confirmingMerge: Bool
    var onMerge: () -> Void
    @Environment(\.statusBarRecorder) private var recorder

    var body: some View {
        let steps = StatusBarFit.steps(hasPR: pr != nil, showsUsage: usage != nil)
        ViewThatFits(in: .horizontal) {
            ForEach(steps, id: \.self) { step in row(step, now: now) }
        }
    }

    private func row(_ step: StatusBarFit.Step, now: Date) -> some View {
        HStack(spacing: StatusBarFit.spacing) {
            if let pr {
                PRChipsView(pr: pr, confirmingMerge: $confirmingMerge, onMerge: onMerge, folded: step.prFolded)
                    .fixedSize(horizontal: true, vertical: false)
            }
            if let usage {
                UsagePills(usage: usage, profile: profile, now: now, step: step)
            }
        }
        .fixedSize()
        .onAppear { recorder?.step = step }
    }
}

/// Which slot of the status bar a subview fills: a left chip's role ("branch", "checklist",
/// for the probe's record), or `trailing` for the right end.
struct StatusBarRole: LayoutValueKey {
    static let defaultValue = "chip"
    static let trailing = "trailing"
}

/// Lays the status bar out on one line with `StatusBarFit`: the left chips from the leading
/// edge, the right end against the trailing edge, each chip given its width by the fit.
///
/// Measuring is the cost: each left chip is a `ViewThatFits` measured three ways, and a layout
/// pass asks for the plan twice (size, then place). So the chips are measured once per change of
/// the bar's content (`updateCache` drops them) and the plan is kept for the last width. The row
/// is always one chip tall (`height`), so its height never depends on what it shows.
struct StatusBarRow: Layout {
    var recorder: StatusBarRecorder?

    /// One chip's height: 11 pt text in a 5 pt vertical padding (`statusChip`), the same for every
    /// chip, pill and PR chip the bar draws.
    static let height: CGFloat = 24

    struct Plan {
        var widths: [Double]
        var trailingRoom: Double
        var trailingWidth: Double
        var needed: Double
    }

    /// What the row measured, kept until `updateCache` — which SwiftUI calls only when the bar's
    /// own inputs change (`StatusBar` re-evaluated). So the rule for anything put in the bar:
    /// every chip's size must be a pure function of `StatusBar`'s inputs. A chip with its own
    /// `@State`, observed object or timeline could change size without invalidating this cache,
    /// and would be drawn at its stale width; drive such a change from `StatusBar` instead (as the
    /// 30 s redraw is, around the whole row).
    struct Cache {
        /// The left chips' measurements, in subview order; nil until first needed.
        var chips: [StatusBarFit.Chip]?
        /// The plans for the last few widths asked about (nil width = the row's ideal). A layout
        /// pass asks at more than one width (the ideal, then the room given), so one kept plan was
        /// replaced on every pass.
        var plans: [(width: CGFloat?, plan: Plan)] = []
    }

    func makeCache(subviews: Subviews) -> Cache { Cache() }

    /// The bar's content changed (a chip's text, a chip added or gone, the right end's state):
    /// measure again.
    func updateCache(_ cache: inout Cache, subviews: Subviews) { cache = Cache() }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout Cache) -> CGSize {
        let plan = plan(proposal.width, subviews, &cache)
        let width = proposal.width.map { $0.isFinite ? $0 : plan.needed } ?? plan.needed
        return CGSize(width: width, height: Self.height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout Cache) {
        let plan = plan(bounds.width, subviews, &cache)
        var x = bounds.minX
        var i = 0
        for view in subviews {
            if view[StatusBarRole.self] == StatusBarRole.trailing {
                view.place(at: CGPoint(x: bounds.maxX - plan.trailingWidth, y: bounds.midY), anchor: .leading,
                           proposal: ProposedViewSize(width: plan.trailingRoom, height: bounds.height))
                continue
            }
            let width = plan.widths[i]
            view.place(at: CGPoint(x: x, y: bounds.midY), anchor: .leading,
                       proposal: ProposedViewSize(width: width, height: bounds.height))
            x += width + StatusBarFit.spacing
            i += 1
        }
        guard let recorder else { return }
        recorder.needed = plan.needed
        recorder.given = bounds.width
        recorder.rowHeight = bounds.height
        recorder.trailingOrigin = CGPoint(x: bounds.maxX - plan.trailingWidth, y: bounds.midY)
        let left = subviews.filter { $0[StatusBarRole.self] != StatusBarRole.trailing }
        for (n, (view, chip)) in zip(left, chips(subviews, &cache)).enumerated() {
            recorder.chips[view[StatusBarRole.self]] = .init(given: plan.widths[n], least: chip.least, floor: chip.floor,
                                                            comfort: chip.comfort, ideal: chip.ideal)
        }
    }

    /// A chip's widths as it draws them: its least (its icon alone, or whole for one that never
    /// shrinks), its whole width, and its floor: `cutFloor` when its text is drawn there, else
    /// (a short word) its whole width.
    private static func chip(_ view: LayoutSubview) -> StatusBarFit.Chip {
        let least = view.sizeThatFits(ProposedViewSize(width: 0, height: nil)).width
        let ideal = view.sizeThatFits(.unspecified).width
        let atFloor = view.sizeThatFits(ProposedViewSize(width: StatusBarFit.cutFloor, height: nil)).width
        return StatusBarFit.Chip(least: least, ideal: ideal, floor: atFloor > least + 0.5 ? StatusBarFit.cutFloor : ideal)
    }

    /// The left chips' measurements: the cached ones, else measured now and kept.
    private func chips(_ subviews: Subviews, _ cache: inout Cache) -> [StatusBarFit.Chip] {
        if let chips = cache.chips { return chips }
        let chips = subviews.filter { $0[StatusBarRole.self] != StatusBarRole.trailing }.map(Self.chip)
        cache.chips = chips
        return chips
    }

    /// `width` nil or infinite: every chip whole and the widest right end (the row's ideal).
    private func plan(_ width: CGFloat?, _ subviews: Subviews, _ cache: inout Cache) -> Plan {
        if let kept = cache.plans.first(where: { $0.width == width }) { return kept.plan }
        PerfCounters.statusBarPlans += 1
        let trailing = subviews.first { $0[StatusBarRole.self] == StatusBarRole.trailing }
        let chips = chips(subviews, &cache)
        let gaps = StatusBarFit.spacing * Double(max(0, chips.count - 1))
            + (trailing != nil && !chips.isEmpty ? StatusBarFit.trailingGap : 0)
        var room: Double? = width.flatMap { $0.isFinite ? Double($0) - gaps : nil }
        var trailingRoom: Double? = nil, trailingWidth = 0.0
        if let trailing {
            // Nil room (the row's ideal): the widest right end.
            trailingRoom = room.map { StatusBarFit.trailingRoom($0, chips: chips) }
            trailingWidth = trailing.sizeThatFits(ProposedViewSize(width: trailingRoom.map { CGFloat($0) },
                                                                   height: nil)).width
            room = room.map { $0 - trailingWidth }
        }
        let widths = room.map { StatusBarFit.widths($0, chips: chips) } ?? chips.map(\.ideal)
        let needed = widths.reduce(0, +) + gaps + trailingWidth
        let plan = Plan(widths: widths, trailingRoom: trailingRoom ?? trailingWidth,
                        trailingWidth: trailingWidth, needed: needed)
        cache.plans = [(width, plan)] + cache.plans.prefix(3)
        return plan
    }
}
