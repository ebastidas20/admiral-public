import SwiftUI
import AppKit
import AdmiralCore

/// The Chat column as an AppKit table: views only for the rows on screen, reused as the reader
/// scrolls, at heights measured once per row and kept (`ChatListHeights`) — the way native chat and
/// mail lists scroll. Each cell hosts the row's own SwiftUI view (`ChatListRowContent`), so a row
/// looks and behaves as it did in the SwiftUI column; only laying out the column is AppKit's.
///
/// The reader's place is kept by anchor (`ChatList.Anchor`): before any change — a page prepended,
/// a row measured, an item appended while they read above — the first row in view and its offset
/// are noted, and after it the viewport is put back on that row. A reader at the bottom (within
/// 40 pt) stays at the bottom through every change, the viewport's own included (the composer, an
/// overlay or a strip growing under it). `ADMIRAL_CHAT_TABLE=off` brings back the SwiftUI column.
struct ChatListView: NSViewRepresentable {
    let rows: [ChatListRow]
    let render: ChatListRender
    let options: ChatTimeline.Options
    /// Bumped to take the reader to the bottom (opening, Jump to latest, a send, Clear Chat).
    let bottomRequest: ChatListBottomRequest
    /// The reader reached, or left, the bottom.
    let onAtBottom: (Bool) -> Void
    /// The reader nears the top: time for the next older page.
    let onNearTop: () -> Void

    func makeCoordinator() -> ChatListController { ChatListController() }

    func makeNSView(context: Context) -> NSScrollView { context.coordinator.scroll }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        let controller = context.coordinator
        controller.onAtBottom = onAtBottom
        controller.onNearTop = onNearTop
        controller.update(rows: rows, render: render.with(context.environment), options: options,
                          bottomRequest: bottomRequest)
    }

    /// Whatever it is offered: the chat fills its pane. Without this SwiftUI asked the scroll view
    /// for its Auto Layout fitting size on every layout of the window — a temporary constraint
    /// engine over the table and every cell in it, about a sixth of each root layout (build 195).
    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSScrollView, context: Context) -> CGSize? {
        CGSize(width: proposal.width ?? 400, height: proposal.height ?? 400)
    }

    static func dismantleNSView(_ scroll: NSScrollView, coordinator: ChatListController) {
        coordinator.tearDown()
    }
}

/// A request to go to the bottom: a new serial is a new request.
struct ChatListBottomRequest: Equatable {
    var serial = 0
    var animated = false

    mutating func request(animated: Bool) {
        serial += 1
        self.animated = animated
    }
}

/// What a cell draws besides its row: the tab, the row choices, and the environment — each cell is
/// its own `NSHostingView`, which inherits none of the Chat view's, so it is handed down here.
struct ChatListRender {
    let session: AgentSession
    let model: AppModel
    let rowChoices: ChatRowChoices
    let turnTokensExpanded: Bool
    let toggleRun: (Int) -> Void
    private(set) var environment = EnvironmentValues()

    /// What, if it changes, every cell on screen draws again for (heights are kept by `ChatListHeights`).
    struct Key: Equatable {
        var accent: AccentStyle
        var colorScheme: ColorScheme
        var fullWidth: Bool
        var controlsRevealed: Bool
        var toolCardsStartExpanded: Bool
        var turnTokensExpanded: Bool
        var session: UUID
        var avatar: [String?]
    }

    var key: Key {
        Key(accent: environment.accentStyle, colorScheme: environment.colorScheme,
            fullWidth: environment.chatFullWidth, controlsRevealed: environment.chatControlsRevealed,
            toolCardsStartExpanded: environment.toolCardsStartExpanded, turnTokensExpanded: turnTokensExpanded,
            session: session.id, avatar: [session.avatarColorHex, session.avatarSymbolName, session.cwd,
                                          session.displayTitle])
    }

    func with(_ environment: EnvironmentValues) -> ChatListRender {
        var copy = self
        copy.environment = environment
        return copy
    }

    /// The hosted view of `row` at the column's `width`. `report` hears the height it lays out at;
    /// with none, the view is only being measured (its own height, not filling a cell).
    func view(_ row: ChatListRow, width: CGFloat, scrolling: ChatListScrolling,
              report: ((CGFloat) -> Void)?) -> AnyView {
        let env = environment
        return AnyView(
            ChatListCellRoot(content: ChatListRowContent(row: row, session: session,
                                                         turnTokensExpanded: turnTokensExpanded,
                                                         toggleRun: toggleRun),
                             gap: row.gap, width: width, scrolling: scrolling, report: report)
                .id(row.id)   // a reused cell starts the new row afresh, never with the last one's state
                .environment(\.chatRowChoices, rowChoices)
                .environment(\.openURL, env.openURL)
                .environment(\.chatOpenWindow, env.openWindow)
                .environment(\.modelRef, ModelRef(model: model))
                .environment(\.chatFullWidth, env.chatFullWidth)
                .environment(\.chatControlsRevealed, env.chatControlsRevealed)
                .environment(\.toolCardsStartExpanded, env.toolCardsStartExpanded)
                .environment(\.colorScheme, env.colorScheme)
                .admiralAccent(env.accentStyle)
                .environmentObject(model))
    }
}

/// A scroll gesture (or its momentum) is running: cells take no hover meanwhile (`ChatListHitGate`).
@MainActor @Observable final class ChatListScrolling {
    var on = false
    func set(_ value: Bool) { if on != value { on = value } }
}

/// A row at the column's width, top-aligned in its cell, reporting the height it takes (its own,
/// whatever the cell's frame: the content is fixed vertically).
private struct ChatListCellRoot: View {
    let content: ChatListRowContent
    let gap: CGFloat
    let width: CGFloat
    let scrolling: ChatListScrolling
    let report: ((CGFloat) -> Void)?

    var body: some View {
        let row = content
            .padding(.top, gap)
            .frame(width: width, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
            .ignoresSafeArea()
        if let report {
            row
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { report($0) }
                .modifier(ChatListHitGate(scrolling: scrolling))
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                .ignoresSafeArea()
        } else {
            row
        }
    }
}

/// No hover while a scroll gesture runs: rows sliding under a still pointer each flipped their
/// hover. Reads the flag here, so a flip redraws this gate and not the row.
private struct ChatListHitGate: ViewModifier {
    let scrolling: ChatListScrolling
    func body(content: Content) -> some View { content.allowsHitTesting(!scrolling.on) }
}

// MARK: - The table

/// The table and its scroll view, their data source and delegate, the heights, and the reader's place.
@MainActor final class ChatListController: NSObject, NSTableViewDataSource, NSTableViewDelegate {
    let scroll: NSScrollView = ChatListScrollView()
    private let table = ChatListTableView()
    private var clip: NSClipView { scroll.contentView }

    private var rows: [ChatListRow] = []
    private var index: [ChatListRow.ID: Int] = [:]
    /// What `heightOfRow` answers, by row: measured, or a stand-in until it is.
    private var heights: [CGFloat] = []
    private var cache = ChatListHeights()
    private var render: ChatListRender?
    private var renderKey: ChatListRender.Key?
    private var options = ChatTimeline.Options()
    private var handledBottom = 0
    private let scrolling = ChatListScrolling()
    /// The reader is at the bottom, as of their last scroll: kept there through every change.
    private var pinned = true
    private var animatingToBottom = false
    /// Set while this moves the viewport itself, so the move isn't read as the reader's.
    private var adjusting = false
    private var lastBounds = NSRect.zero
    /// The viewport changed size this turn of the loop (`viewportResized`).
    private var resizing = false
    private var reportedAtBottom = true
    private var measureScheduled = false
    /// Rows whose cell reported a new height, noted together on the next turn of the loop (or by
    /// the next change, whichever comes first). By id: a change in between moves their indexes.
    private var reported: Set<ChatListRow.ID> = []
    private var reportScheduled = false
    private lazy var measurer: NSHostingController<AnyView> = {
        let controller = NSHostingController(rootView: AnyView(EmptyView()))
        controller.sizingOptions = []
        return controller
    }()
    private var observers: [NSObjectProtocol] = []
    /// Bumped by each width change while it lasts (`keyMaybeChanged`).
    private var widthSettle = 0
    private var mouseMonitor: Any?
    /// When the clip view last moved during a scroll gesture, for the hover gate's fallback.
    private var lastScrollMove: CFTimeInterval = 0
    private var gateCheckScheduled = false

    var onAtBottom: (Bool) -> Void = { _ in }
    var onNearTop: () -> Void = {}

    static let cellID = NSUserInterfaceItemIdentifier("chat-row")

    override init() {
        super.init()
        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("chat"))
        column.resizingMask = .autoresizingMask
        table.addTableColumn(column)
        table.headerView = nil
        table.style = .plain
        table.backgroundColor = .clear
        table.gridStyleMask = []
        table.intercellSpacing = .zero
        table.selectionHighlightStyle = .none
        table.allowsEmptySelection = true
        table.focusRingType = .none
        table.usesAutomaticRowHeights = false
        table.rowSizeStyle = .custom
        table.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        table.dataSource = self
        table.delegate = self

        // The system's scroller style, as the chat always had; only tables and code blocks inside
        // force an overlay one.
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = false
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        scroll.borderType = .noBorder
        scroll.documentView = table
        scroll.setAccessibilityIdentifier("chat-content")
        clip.drawsBackground = false
        clip.postsBoundsChangedNotifications = true
        clip.postsFrameChangedNotifications = true
        scroll.postsFrameChangedNotifications = true

        let center = NotificationCenter.default
        for name in [NSView.boundsDidChangeNotification, NSView.frameDidChangeNotification] {
            observers.append(center.addObserver(forName: name, object: clip, queue: nil) { [weak self] _ in
                MainActor.assumeIsolated { self?.clipChanged() }
            })
        }
        // The scroll view's own size too: a size change may reach the clip view only in a later layout.
        observers.append(center.addObserver(forName: NSView.frameDidChangeNotification, object: scroll,
                                            queue: nil) { [weak self] _ in
            MainActor.assumeIsolated { self?.viewportResized() }
        })
        observers.append(center.addObserver(forName: NSScrollView.willStartLiveScrollNotification, object: scroll,
                                            queue: nil) { [weak self] _ in
            MainActor.assumeIsolated {
                PerfCounters.liveScrolls += 1
                self?.scrolling.set(true)
                self?.lastScrollMove = CACurrentMediaTime()
                self?.checkHoverGate()
            }
        })
        observers.append(center.addObserver(forName: NSScrollView.didEndLiveScrollNotification, object: scroll,
                                            queue: nil) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.scrolling.set(false)
                self?.scheduleMeasuring()
            }
        })
        mouseMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) {
            [weak self] event in
            MainActor.assumeIsolated {
                guard let self, self.scrolling.on, event.window === self.scroll.window else { return }
                let point = self.scroll.convert(event.locationInWindow, from: nil)
                if self.scroll.bounds.contains(point) { self.openHoverGate() }
            }
            return event
        }
        (scroll as? ChatListScrollView)?.onEndLiveResize = { [weak self] in self?.settleWidth() }
    }

    func tearDown() {
        observers.forEach(NotificationCenter.default.removeObserver)
        observers = []
        if let mouseMonitor { NSEvent.removeMonitor(mouseMonitor) }
        mouseMonitor = nil
    }

    /// The hover gate opens again: at a click in the chat (before the click is dispatched, so it
    /// lands — the cells' views take the change now), or when the clip view has not moved for
    /// half a second while a gesture was thought to run (its end notification never came).
    private func openHoverGate() {
        guard scrolling.on else { return }
        scrolling.set(false)
        for row in visibleRows(in: clip.bounds) {
            (table.view(atColumn: 0, row: row, makeIfNecessary: false) as? ChatListCell)?.host.layoutSubtreeIfNeeded()
        }
        scheduleMeasuring()
    }

    private func checkHoverGate() {
        guard scrolling.on, !gateCheckScheduled else { return }
        gateCheckScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.gateCheckScheduled = false
                if CACurrentMediaTime() - self.lastScrollMove >= 0.5 {
                    self.openHoverGate()
                } else {
                    self.checkHoverGate()
                }
            }
        }
    }

    /// The column's width: the pane less its 28 pt margins, capped unless Settings → Chat says full width.
    private var columnWidth: CGFloat {
        let full = render?.environment.chatFullWidth ?? false
        return min(max(clip.bounds.width - 56, 0), ChatColumn.maxWidth(fullWidth: full))
    }

    private var heightKey: ChatListHeights.Key { .init(width: Double(columnWidth), options: options) }

    // MARK: Updates

    func update(rows newRows: [ChatListRow], render: ChatListRender, options: ChatTimeline.Options,
                bottomRequest: ChatListBottomRequest) {
        if Self.probing { Self.probeCurrent = self }
        self.render = render
        self.options = options
        let key = render.key
        if key != renderKey {
            renderKey = key
            redrawVisible()
        }
        keyMaybeChanged()
        apply(newRows)
        if bottomRequest.serial != handledBottom {
            handledBottom = bottomRequest.serial
            scrollToBottom(animated: bottomRequest.animated)
        }
    }

    /// The new rows into the table: removals, inserts and reloads by id, never a reload of the list.
    private func apply(_ newRows: [ChatListRow]) {
        let diff = ChatList.diff(old: rows, new: newRows)
        guard !diff.isEmpty else { return }
        keepingPlace(exactAbove: !diff.inserted.isEmpty) {
            let previous = Dictionary(zip(rows.map(\.id), heights), uniquingKeysWith: { a, _ in a })
            rows = newRows
            index = Dictionary(zip(newRows.map(\.id), newRows.indices), uniquingKeysWith: { a, _ in a })
            // A changed row stands at its old height until it is measured (a streaming reply grows).
            heights = newRows.map { height(for: $0, standIn: previous[$0.id]) }
            if diff.reloadAll {
                table.reloadData()
                return
            }
            table.beginUpdates()
            if !diff.removed.isEmpty { table.removeRows(at: diff.removed, withAnimation: []) }
            if !diff.inserted.isEmpty { table.insertRows(at: diff.inserted, withAnimation: []) }
            table.endUpdates()
            for row in diff.changed { configureVisible(row) }
            if !diff.changed.isEmpty { noteHeights(diff.changed) }
        }
        cache.retain(only: Set(newRows.map(\.id)))
        measureNearView()
        scheduleMeasuring()
    }

    /// The heights' key may have changed. New row choices take effect at once. A new width alone —
    /// a live resize, the sidebar sliding open — changes every frame while it lasts, and forgetting
    /// and measuring every height each frame cost more than the resize: the heights are kept
    /// meanwhile, the cells on screen lay out at the new width and report theirs, and the key moves
    /// once the width has held for a moment (or the live resize ends).
    private func keyMaybeChanged() {
        let key = heightKey
        guard let current = cache.key, current != key else { return }
        guard current.options == key.options, !rows.isEmpty else {
            keyChanged()
            return
        }
        redrawVisible()
        widthSettle += 1
        let settle = widthSettle
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
            MainActor.assumeIsolated {
                guard let self, settle == self.widthSettle, !self.scroll.inLiveResize else { return }
                self.settleWidth()
            }
        }
    }

    /// The width has settled: the heights move to it.
    private func settleWidth() {
        widthSettle += 1
        if cache.key != heightKey { keyChanged() }
    }

    /// A new column width or new row choices: every height is measured again (as it comes near).
    private func keyChanged() {
        cache.use(heightKey)
        guard !rows.isEmpty else { return }
        keepingPlace {
            heights = rows.map { height(for: $0, standIn: nil) }
            noteHeights(IndexSet(integersIn: rows.indices))
        }
        redrawVisible()
        measureNearView()
        scheduleMeasuring()
    }

    private func height(for row: ChatListRow, standIn: CGFloat?) -> CGFloat {
        if let known = cache.height(of: row) { return CGFloat(known) }
        return standIn ?? CGFloat(ChatListHeights.estimate(row, width: Double(columnWidth)))
    }

    private func noteHeights(_ rows: IndexSet) {
        PerfCounters.tableHeightNotes += 1
        table.noteHeightOfRows(withIndexesChanged: rows)
    }

    /// Runs `change`, then puts the reader back: at the bottom if they were there, else on the row
    /// at the viewport's middle (or the nearest one still shown) at the offset it had. Nothing animates.
    ///
    /// The place is read from the table's own row geometry — what is on screen; a height a cell
    /// reported is in `heights` a turn before the table has it — and put back from `heights` once
    /// every height is handed to the table. `exactAbove` (a page prepended): the rows above the
    /// anchor that are still estimates are measured first, so the restore lands exactly.
    private func keepingPlace(exactAbove: Bool = false, _ change: () -> Void) {
        let wasPinned = pinned
        let anchor = wasPinned ? nil
            : ChatList.Anchor.capture(ids: rows.map(\.id), heights: tableHeights(),
                                      viewportTop: Double(clip.bounds.minY),
                                      viewportHeight: Double(clip.bounds.height))
        adjusting = true
        defer { adjusting = false }
        NSAnimationContext.beginGrouping()
        NSAnimationContext.current.duration = 0
        NSAnimationContext.current.allowsImplicitAnimation = false
        change()
        noteReported()
        let kept = anchor?.rows.first { index[$0.id] != nil }
        if exactAbove, let kept, let at = index[kept.id] {
            let changed = IndexSet((0..<at).filter { cache.needsMeasure(rows[$0]) && measure($0) })
            if !changed.isEmpty { noteHeights(changed) }
        }
        table.tile()
        NSAnimationContext.endGrouping()
        if wasPinned {
            moveToBottom()
        } else if let anchor, let kept,
                  let top = anchor.viewportTop(ids: rows.map(\.id), heights: heights.map(Double.init)) {
            if Self.probing { PerfCounters.lastAnchor = "\(kept.id) at \(Int(kept.offset)) pt from the top" }
            move(toTop: CGFloat(top))
        }
        pinned = wasPinned || atBottom
        reportAtBottom()
    }

    /// The heights the table lays its rows out at, row by row.
    private func tableHeights() -> [Double] {
        (0..<min(table.numberOfRows, rows.count)).map { Double(table.rect(ofRow: $0).height) }
    }

    /// Hands the table the heights cells reported since the last time.
    private func noteReported() {
        guard !reported.isEmpty else { return }
        let changed = IndexSet(reported.compactMap { index[$0] })
        reported = []
        if !changed.isEmpty { noteHeights(changed) }
    }

    // MARK: Heights

    /// One row measured offscreen at the column's width, as its cell will lay it out.
    private func measure(_ i: Int) -> Bool {
        guard let render else { return false }
        let row = rows[i]
        measurer.rootView = render.view(row, width: columnWidth, scrolling: scrolling, report: nil)
        let height = ceil(measurer.sizeThatFits(in: CGSize(width: columnWidth, height: 100_000)).height)
        PerfCounters.tableRowsMeasured += 1
        cache.record(row, height: Double(height))
        guard heights[i] != height else { return false }
        heights[i] = height
        return true
    }

    /// The rows in view and half a screen either way, measured now, before they are drawn.
    private func measureNearView() {
        guard render != nil, columnWidth > 0 else { return }
        let near = visibleRows(in: clip.bounds.insetBy(dx: 0, dy: -clip.bounds.height / 2)).filter {
            cache.needsMeasure(rows[$0])
        }
        guard !near.isEmpty else { return }
        keepingPlace {
            let changed = IndexSet(near.filter(measure))
            if !changed.isEmpty { noteHeights(changed) }
        }
    }

    /// Every other row, nearest first, a few milliseconds a turn of the loop and never during a scroll
    /// gesture, so a page paged in has its real heights before the reader gets to it.
    private func scheduleMeasuring() {
        guard !measureScheduled, render != nil, rows.contains(where: cache.needsMeasure) else { return }
        measureScheduled = true
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated { self?.measureSome() }
        }
    }

    private func measureSome() {
        measureScheduled = false
        // Not while the reader scrolls: the rows they reach are measured as they near the view
        // (`measureNearView`); the rest wait for the gesture to end (it schedules this again).
        guard columnWidth > 0, !scrolling.on else { return }
        let budget = 0.006
        let start = CACurrentMediaTime()
        let middle = visibleRows(in: clip.bounds).lowerBound
        let order = rows.indices.filter { cache.needsMeasure(rows[$0]) }.sorted { abs($0 - middle) < abs($1 - middle) }
        guard !order.isEmpty else { return }
        keepingPlace {
            var changed = IndexSet()
            for i in order {
                if measure(i) { changed.insert(i) }
                if CACurrentMediaTime() - start > budget { break }
            }
            if !changed.isEmpty { noteHeights(changed) }
        }
        scheduleMeasuring()
    }

    /// A cell laid its row out at `height` (a tool card opened, a card's text grew): kept, and noted
    /// on the next turn of the loop — never inside the table's own layout pass.
    private func cellReported(_ row: ChatListRow, height: CGFloat) {
        guard let i = index[row.id], rows[i] == row else { return }
        let height = ceil(height)
        cache.record(row, height: Double(height))
        guard heights[i] != height else { return }
        heights[i] = height
        reported.insert(row.id)
        guard !reportScheduled else { return }
        reportScheduled = true
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.reportScheduled = false
                guard !self.reported.isEmpty else { return }
                self.keepingPlace {}   // notes them
            }
        }
    }

    // MARK: Cells

    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }

    func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
        row < heights.count ? max(heights[row], 1) : 1
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let cell: ChatListCell
        if let reused = tableView.makeView(withIdentifier: Self.cellID, owner: nil) as? ChatListCell {
            cell = reused
            PerfCounters.tableRowsReused += 1
        } else {
            cell = ChatListCell()
            cell.identifier = Self.cellID
            PerfCounters.tableRowsCreated += 1
        }
        configure(cell, row: rows[row])
        return cell
    }

    func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool { false }

    private func configure(_ cell: ChatListCell, row: ChatListRow) {
        guard let render else { return }
        let width = columnWidth
        guard cell.row != row || cell.renderKey != renderKey || cell.width != width else { return }
        cell.row = row
        cell.renderKey = renderKey
        cell.width = width
        cell.host.rootView = render.view(row, width: width, scrolling: scrolling) { [weak self] height in
            self?.cellReported(row, height: height)
        }
    }

    private func configureVisible(_ row: Int) {
        guard row < rows.count,
              let cell = table.view(atColumn: 0, row: row, makeIfNecessary: false) as? ChatListCell else { return }
        configure(cell, row: rows[row])
    }

    private func redrawVisible() {
        for row in visibleRows(in: clip.bounds) { configureVisible(row) }
    }

    /// The rows the table lays out in `rect` (document coordinates), within the rows there are.
    private func visibleRows(in rect: NSRect) -> Range<Int> {
        let range = table.rows(in: rect)
        guard range.location != NSNotFound, range.location < rows.count else { return 0..<0 }
        return range.location..<min(range.location + range.length, rows.count)
    }

    // MARK: The reader's place

    /// The viewport's top at the bottom of the chat (the clip view clamps, insets included).
    private var bottomTop: CGFloat {
        clip.constrainBoundsRect(NSRect(origin: NSPoint(x: 0, y: 1e9), size: clip.bounds.size)).origin.y
    }

    private var atBottom: Bool { ChatList.atBottom(top: Double(clip.bounds.minY), bottomTop: Double(bottomTop)) }

    private func move(toTop top: CGFloat) {
        let origin = clip.constrainBoundsRect(NSRect(origin: NSPoint(x: 0, y: top), size: clip.bounds.size)).origin
        guard origin != clip.bounds.origin else { return }
        let was = adjusting
        adjusting = true
        clip.scroll(to: origin)
        scroll.reflectScrolledClipView(clip)
        adjusting = was
    }

    private func moveToBottom() { move(toTop: bottomTop) }

    private func scrollToBottom(animated: Bool) {
        pinned = true
        guard animated, clip.window != nil else {
            moveToBottom()
            reportAtBottom()
            return
        }
        animatingToBottom = true
        reportAtBottom()
        let target = NSPoint(x: 0, y: bottomTop)
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = 0.2
            context.timingFunction = CAMediaTimingFunction(name: .easeOut)
            clip.animator().setBoundsOrigin(target)
        }, completionHandler: { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.animatingToBottom = false
                // The chat may have grown meanwhile.
                if self.pinned { self.moveToBottom() }
                self.scroll.reflectScrolledClipView(self.clip)
                self.reportAtBottom()
            }
        })
    }

    /// The clip view moved or changed size: the reader scrolled, the pane was resized, or the
    /// viewport grew or shrank under them (the composer, an overlay, a strip).
    private func clipChanged() {
        let bounds = clip.bounds
        defer { lastBounds = clip.bounds }
        if bounds.width != lastBounds.width {
            keyMaybeChanged()
            viewportResized()
        } else if bounds.height != lastBounds.height {
            viewportResized()
        } else if !adjusting, !animatingToBottom, !resizing, bounds.minY != lastBounds.minY {
            if scrolling.on { lastScrollMove = CACurrentMediaTime() }
            pinned = atBottom
            measureNearView()
            if !pinned, ChatList.nearTop(top: Double(bounds.minY + scroll.contentInsets.top),
                                         viewport: Double(bounds.height)) {
                DispatchQueue.main.async { [weak self] in MainActor.assumeIsolated { self?.onNearTop() } }
            }
        }
        reportAtBottom()
    }

    /// The viewport changed size (the composer, an overlay or a strip under it, the pane). A pinned
    /// reader goes to the bottom now — and again on the next turn, once the layout has settled: as
    /// the scroll view is laid out AppKit can move the clip view back to its old origin after this
    /// ran (a composer growing left the reader exactly its growth short of the bottom, and that move,
    /// read as the reader's own scroll, unpinned them). So until then no move unpins.
    private func viewportResized() {
        if pinned { moveToBottom() }
        guard !resizing else { return }
        resizing = true
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.scroll.layoutSubtreeIfNeeded()
                if self.pinned { self.moveToBottom() }
                self.lastBounds = self.clip.bounds
                self.resizing = false
                self.reportAtBottom()
            }
        }
    }

    /// Tells the Chat view when "at the bottom" flips (the jump button, paging, the history drop) —
    /// on the next turn, never inside its own update.
    private func reportAtBottom() {
        let now = animatingToBottom || pinned
        guard now != reportedAtBottom else { return }
        reportedAtBottom = now
        DispatchQueue.main.async { [weak self] in MainActor.assumeIsolated { self?.onAtBottom(now) } }
    }
}

// MARK: - Probe

extension ChatListController {
    /// This process runs the scroll probe: only then is the table's probe bookkeeping kept.
    static let probing = ProcessInfo.processInfo.arguments.contains("-probeChatScroll")

    /// Probe only (`-probeChatScroll`): the Chat table updated last.
    nonisolated(unsafe) static weak var probeCurrent: ChatListController?

    /// The row holding the viewport's middle: its id, and its top's distance from the viewport's top.
    func probeRowNearMiddle() -> (id: String, screenTop: CGFloat)? {
        let middle = clip.bounds.midY
        let row = table.row(at: NSPoint(x: 1, y: middle))
        guard row >= 0, row < rows.count else { return nil }
        return ("\(rows[row].id)", table.rect(ofRow: row).minY - clip.bounds.minY)
    }

    /// Where the row with that id starts, from the viewport's top; nil when it is not in the table.
    func probeScreenTop(of id: String) -> CGFloat? {
        guard let row = rows.firstIndex(where: { "\($0.id)" == id }) else { return nil }
        return table.rect(ofRow: row).minY - clip.bounds.minY
    }
}

/// The chat's scroll view, counting the fitting-size asks it gets (`ChatListView.sizeThatFits` should
/// leave none) for the scroll probe.
private final class ChatListScrollView: NSScrollView {
    /// A live resize of the window ended (the table's heights move to the new width then).
    var onEndLiveResize: () -> Void = {}

    override func viewDidEndLiveResize() {
        super.viewDidEndLiveResize()
        onEndLiveResize()
    }

    override var fittingSize: NSSize {
        PerfCounters.chatFittingSizes += 1
        return super.fittingSize
    }
}

/// The chat's table: no selection, no background, and every view in a row may take the focus (a
/// question's text field, a selectable text) on its first click.
private final class ChatListTableView: NSTableView {
    override func validateProposedFirstResponder(_ responder: NSResponder, for event: NSEvent?) -> Bool { true }
    override var acceptsFirstResponder: Bool { false }
    override func drawBackground(inClipRect clipRect: NSRect) {}
}

/// A cell's hosting view, counting its layouts for the scroll probe.
private final class ChatListHostingView: NSHostingView<AnyView> {
    override func layout() {
        PerfCounters.tableCellLayouts += 1
        super.layout()
    }
}

/// One reusable row: an `NSHostingView` holding the row's SwiftUI view, at the column's width and
/// centred in the pane.
private final class ChatListCell: NSTableCellView {
    let host = ChatListHostingView(rootView: AnyView(EmptyView()))
    var row: ChatListRow?
    var renderKey: ChatListRender.Key?

    var width: CGFloat = 0 {
        didSet { if width != oldValue { placeHost() } }
    }

    init() {
        super.init(frame: .zero)
        host.sizingOptions = []
        addSubview(host)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not used") }

    override func resizeSubviews(withOldSize oldSize: NSSize) { placeHost() }

    override func layout() {
        super.layout()
        placeHost()
    }

    private func placeHost() {
        let x = max(0, ((bounds.width - width) / 2).rounded())
        let frame = NSRect(x: x, y: 0, width: width, height: bounds.height)
        if host.frame != frame { host.frame = frame }
    }
}
