import SwiftUI
import AppKit
import UniformTypeIdentifiers
import AdmiralCore

/// The Chat rendering of a claude session: what you asked, what the agent said when it
/// stopped, and the moments it needs you. Thinking never appears; tool calls and hook notices
/// show inline, or fold into one row per run when Settings → Chat says so (`ChatRows`); while
/// the agent works there is one "Working…" row, whose tooltip names its current action.
///
/// It only renders the ledger (`SessionManager.chats`) and types into the same PTY the
/// Terminal view shows — it keeps no conversation state of its own, which is what keeps the
/// two views in step.
struct ChatView: View {
    @Environment(\.accentStyle) private var accentStyle
    @EnvironmentObject var model: AppModel
    let session: AgentSession

    @State private var position = ScrollPosition(edge: .bottom)
    @State private var isAtBottom = true
    /// A scroll gesture (or its momentum) is running.
    @State private var scrolling = false
    @State private var expandedRuns: Set<Int> = []
    @Environment(\.chatActivityRunsStartExpanded) private var runsStartExpanded

    /// Older items paged in above the live window as the reader scrolls up (`ChatHistory`).
    /// Switching tabs frees them (the view is `.id`'d per session), and so does settling back at
    /// the bottom (`dropHistoryIfFollowing`): only after a second there, since dropping them the
    /// moment the bottom was touched made the scroll jumpy.
    @State private var history: [ChatItem] = []
    /// Where paging found nothing older, kept against the item it paged before (`PagingEnd`).
    @State private var pagingEnd = ChatHistory.PagingEnd()
    @State private var loadingHistory = false
    /// Bumped by a clear: a page read before it must not land after it.
    @State private var clearEpoch = 0
    /// The latest scroll geometry: where the reader is, and how tall the content is. In a box
    /// SwiftUI doesn't observe: the offset changes every frame of a scroll, and as state each
    /// write dirtied the whole (eager) column. Nothing draws from these; paging reads them.
    @State private var geometry = ScrollGeometryBox()
    /// Set just before a page is prepended: the reader's content offset and the content height
    /// then. When the taller content lays out, the offset is pushed down by exactly the added
    /// height, so what they were reading stays put.
    @State private var pendingPrepend: (offset: CGFloat, height: CGFloat)?

    private var chat: ChatTranscript { model.sessions.chats[session.id] ?? .empty }
    /// The open question the overlay is asking, if any: the one place that decides the overlay is up.
    private var overlayAsk: (id: Int, questions: [AskQuestion])? {
        chat.openAsk.flatMap { AskDraft.usesOverlay($0.questions) ? $0 : nil }
    }

    private var isWorking: Bool { session.status == .busy && !chat.isWaiting }

    /// One item, drawn tight against the tool call above it when it continues a run.
    private func itemView(_ item: ChatItem, followers: Set<Int>) -> some View {
        ChatItemView(item: item, session: session, turnTokensExpanded: model.turnTokensMode == .expanded)
            .equatable()
            // A run of tool calls reads as one group: each after the first
            // takes back most of the stack's spacing.
            .padding(.top, followers.contains(item.id) ? Self.toolRunGap - 18 : 0)
    }

    /// The gap between consecutive tool cards (the list's own spacing is 18).
    private static let toolRunGap: CGFloat = 4

    /// The newest running tool call's streamed output, last 6 lines — nil when none is streaming.
    private var liveOutput: String? {
        guard !session.acpLiveOutput.isEmpty else { return nil }
        for item in chat.items.reversed() {
            guard case let .tool(_, tool, _) = item, tool.status == .running,
                  let output = session.acpLiveOutput[tool.id] else { continue }
            let tail = ChatTool.tail(output, lines: 6)
            return tail.isEmpty ? nil : tail
        }
        return nil
    }

    /// History first, then the live window — without an item both happen to hold. Once history
    /// is loaded the live window is anchored to its newest item, so the two never part. Built only
    /// when either changes (`ChatTimeline.Memo`): the body runs far more often than that.
    @State private var timelineMemo = ChatTimeline.Memo()
    private var timeline: ChatTimeline {
        timelineMemo.timeline(history: history, live: chat.items, options: timelineOptions)
    }
    private var timelineOptions: ChatTimeline.Options {
        .init(showActivity: model.showToolCallsInChat, turnTokens: model.turnTokensMode)
    }

    /// Which rows are drawn as themselves (`ChatWindow`) — every other row is a spacer of its
    /// measured height — as one small observable flag per row (`WindowedRow`), which this body never
    /// reads: moving the window redraws only the rows that come in or go out, never this view.
    @State private var windowBox = ChatWindowBox()
    /// The reader's row-local choices (a tool card opened, a diff shown in full, turn tokens open,
    /// a table's sideways offset), kept here by item so a row drawn again after a spell as a spacer
    /// comes back as it was — and at the height it had.
    @State private var rowChoices = ChatRowChoices()
    @Environment(\.chatFullWidth) private var chatFullWidth

    /// The column's spacing, and the first row's distance from its top (the vertical padding; the
    /// history header, when shown, sits above that — an error far inside the window's margin).
    private static let rowSpacing: CGFloat = 18
    private static let rowsLeading: CGFloat = 22

    /// `ADMIRAL_CHAT_WINDOWING=off` draws every row (for comparison). VoiceOver draws every row too:
    /// a spacer is nothing to read, and VoiceOver moves through the rows, not the scroll position.
    private static let windowingAllowed = ProcessInfo.processInfo.environment["ADMIRAL_CHAT_WINDOWING"] != "off"
    private var windowing: Bool { Self.windowingAllowed && !NSWorkspace.shared.isVoiceOverEnabled }
    private var items: [ChatItem] { timeline.items }

    /// `ADMIRAL_CHAT_TABLE=off` brings back the SwiftUI column (`column`) instead of the AppKit
    /// table (`ChatListView`), for comparison and as a fallback.
    private static let tableAllowed = ProcessInfo.processInfo.environment["ADMIRAL_CHAT_TABLE"] != "off"

    /// Bumped to take the table to the bottom (`scrollToBottom`).
    @State private var bottomRequest = ChatListBottomRequest()

    var body: some View {
        let _ = PerfCounters.countChatBody()
        VStack(spacing: 0) {
            conversation
                .onChange(of: chat.items.count) { followTail(); fillIfShort(); dropHistoryIfFollowing() }
                .onChange(of: isAtBottom) { _, atBottom in
                    geometry.atBottomSince = atBottom ? Date() : nil
                    guard atBottom else { return }
                    Task {
                        try? await Task.sleep(for: .seconds(Self.historyDropDwell + 0.1))
                        dropHistoryIfFollowing()   // re-checks: they may have scrolled away again
                    }
                }
                .onChange(of: session.transcriptPath) {
                    forgetRows()
                    fillIfShort()
                }
                // Clear Chat: the history paged in is from before the cut, and paging can't go past it.
                // (`clearChat` already reset the anchor.)
                .onChange(of: model.sessions.chatClearCounts[session.id]) {
                    forgetRows()
                    clearEpoch += 1
                    history = []
                    // Not an end: past 30 post-clear items the first ones leave the live window and are
                    // paged back (`page` itself never goes past the cut).
                    pagingEnd.reset()
                    loadingHistory = false
                    pendingPrepend = nil
                    scrollToBottom(animated: false)
                }
                .onChange(of: isWorking) { followTail() }
                .onAppear {
                    geometry.atBottomSince = Date()
                    scrollToBottom(animated: false)
                    fillIfShort()
                }
                // The history goes with the view, so the live window goes back to the newest page.
                .onDisappear { model.sessions.setChatAnchor(session.id, ts: nil) }
                .overlay(alignment: .bottom) { jumpToLatest }
                .environment(\.openURL, model.chatOpenURL)
                .environment(\.modelRef, ModelRef(model: model))

            if let ask = overlayAsk {
                AskOverlay(
                    questions: ask.questions,
                    onSubmit: { model.answerAsk(ask.questions, answers: $0, for: session) },
                    onCancel: { model.cancelAsk(session) })
                    .id(ask.id)   // a new question starts a fresh draft
            }
            BackgroundStrip(session: session)
            if session.backend.isACP { AcpTabStrip(session: session) }
            ChatComposer(session: session, isWorking: session.status == .busy,
                         overlayAskOpen: overlayAsk != nil, onSend: jumpToBottom)
        }
        .paneBackground(Theme.contentBackground)
    }

    @ViewBuilder private var conversation: some View {
        if Self.tableAllowed { table } else { column }
    }

    // MARK: - The table

    /// The conversation as an AppKit table (`ChatListView`): only the rows on screen have views.
    private var table: some View {
        ChatListView(rows: listRows,
                     render: ChatListRender(session: session, model: model, rowChoices: rowChoices,
                                            turnTokensExpanded: model.turnTokensMode == .expanded,
                                            toggleRun: toggleRun),
                     options: timelineOptions, bottomRequest: bottomRequest,
                     onAtBottom: { atBottom in if isAtBottom != atBottom { isAtBottom = atBottom } },
                     onNearTop: { if !isAtBottom { loadOlder() } })
            .overlay(alignment: .top) { loadingSpinner }
    }

    /// What the table shows, flat (`ChatList.rows`): the same rows, in the same order, as `column`.
    private var listRows: [ChatListRow] {
        let timeline = timeline
        let working = isWorking ? ChatList.Input.Working(since: chat.lastPromptTS, liveOutput: liveOutput) : nil
        return ChatList.rows(.init(timeline: timeline, header: showsHistoryHeader,
                                   empty: timeline.items.isEmpty && historyExhausted, openRuns: expandedRuns,
                                   runsStartOpen: runsStartExpanded, working: working))
    }

    private func toggleRun(_ id: Int) {
        if expandedRuns.contains(id) { expandedRuns.remove(id) } else { expandedRuns.insert(id) }
    }

    /// To the bottom: the table's request, or the SwiftUI column's scroll position.
    private func scrollToBottom(animated: Bool) {
        if Self.tableAllowed {
            bottomRequest.request(animated: animated)
        } else if animated {
            withAnimation(.easeOut(duration: 0.2)) { position.scrollTo(edge: .bottom) }
        } else {
            position.scrollTo(edge: .bottom)
        }
    }

    // MARK: - The SwiftUI column

    /// The conversation as an eager SwiftUI column with far rows drawn as spacers (`ChatWindow`).
    private var column: some View {
        ScrollView {
            // Eager, not lazy: the prepend math needs exact heights (a lazy stack only
            // estimates rows it hasn't drawn), and paging keeps the list small.
            VStack(alignment: .leading, spacing: 18) {
                let timeline = timeline
                if showsHistoryHeader { ChatHistoryHeader() }
                if timeline.items.isEmpty && historyExhausted { ChatEmptyState() }
                let dayBreaks = timeline.dayBreaks
                let toolFollowers = timeline.toolFollowers
                ForEach(timeline.rows) { row in
                    WindowedRow(flag: windowBox.flag(row.id), box: windowBox, id: row.id) {
                        // One unit per row (its day divider with it), measured as it is drawn.
                        VStack(alignment: .leading, spacing: Self.rowSpacing) {
                            if dayBreaks.contains(row.id) { DayDivider(ts: row.ts) }
                            switch row {
                            case let .item(item):
                                itemView(item, followers: toolFollowers)
                            case let .activity(id, run):
                                let open = runsStartExpanded || expandedRuns.contains(id)
                                ActivityRunRow(summary: ChatRows.summary(run), open: open) {
                                    if expandedRuns.contains(id) {
                                        expandedRuns.remove(id)
                                    } else {
                                        expandedRuns.insert(id)
                                    }
                                }
                                if open { ForEach(run) { itemView($0, followers: toolFollowers) } }
                            }
                        }
                        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
                            rowMeasured(row.id, height: height)
                        }
                    }
                }
                if isWorking {
                    WorkingRow(session: session, since: chat.lastPromptTS, liveOutput: liveOutput)
                }
            }
            .environment(\.chatRowChoices, rowChoices)
            // No hover while a scroll gesture runs: rows sliding under a still pointer each
            // flipped their hover; it comes back as the scroll ends.
            .allowsHitTesting(!scrolling)
            .chatColumnWidth(alignment: .leading)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 22)
            .padding(.horizontal, 28)
            .overlay(alignment: .top) { loadingSpinner }
        }
        // Commands only: the scroll view's per-frame write-back of where it is now is dropped
        // (nothing reads it — `geometry` and `isAtBottom` say where the reader is), so a scroll
        // dirties no state. Each `position.scrollTo` is still a change, so it still scrolls.
        .scrollPosition(Binding(get: { position }, set: { _ in }))
        .onScrollPhaseChange { _, phase in
            if scrolling != phase.isScrolling { scrolling = phase.isScrolling }
        }
        // "At the bottom" is `ScrollFit.atBottom` (content coordinates, see there).
        .onScrollGeometryChange(for: Bool.self) { geo in
            ScrollFit(geo).atBottom
        } action: { _, atBottom in
            if isAtBottom != atBottom { isAtBottom = atBottom }
        }
        // Pinned to the bottom: a reader who was at the bottom stays there when the sizes change
        // under them — the content grows (a Working row's live tail, a card opening), or the
        // viewport shrinks (an ask overlay, a strip or a taller composer below it). The two-way
        // binding did this by keeping `.edge(.bottom)`; commands-only, it is re-issued here.
        // Decided on the geometry BEFORE the change (`old`), so a reader scrolled up is never
        // moved; and only on a size change, never on a scroll (no state is written per frame).
        .onScrollGeometryChange(for: ScrollFit.self) { geo in
            ScrollFit(geo)
        } action: { old, new in
            windowBox.visibleHeight = new.containerHeight
            guard old.sizeChanged(to: new), old.atBottom, pendingPrepend == nil else { return }
            position.scrollTo(edge: .bottom)
        }
        .onScrollGeometryChange(for: ScrollSpot.self) { geo in
            ScrollSpot(top: geo.visibleRect.minY, offset: geo.visibleRect.minY + geo.contentInsets.top)
        } action: { _, spot in
            let top = spot.top
            geometry.top = top
            geometry.offset = spot.offset
            // Every half screen scrolled, the window of drawn rows moves with the reader.
            // The window moves with the reader in steps of half a screen, two and a half screens
            // drawn each way: a step brings in only half a screen of rows, two screens ahead.
            if windowing, windowBox.nearsEdge(top: top) { scheduleWindowUpdate() }
            // Near the top of a chat the reader scrolled up through → the next older page.
            // (`!isAtBottom`: before the opening scroll-to-bottom lands, the offset is 0.)
            // Read it a screen and a half ahead, so it is there before the reader reaches the top
            // (the restore keeps them in place wherever they are).
            if top < max(60, windowBox.visibleHeight * 1.5), !isAtBottom, geometry.height > 0,
               pendingPrepend == nil { loadOlder() }
        }
        .onScrollGeometryChange(for: CGFloat.self) { geo in
            geo.containerSize.width
        } action: { _, width in
            windowBox.width = width
            windowKeyChanged()
        }
        .onChange(of: chatFullWidth) { windowKeyChanged() }
        .onChange(of: timelineOptions) { windowKeyChanged() }
        // VoiceOver on: every row drawn (a spacer is nothing to read); off: the window again.
        .onReceive(NSWorkspace.shared.publisher(for: \.isVoiceOverEnabled).dropFirst()
            .receive(on: RunLoop.main)) { _ in
            windowBox.drawAll()
            scheduleWindowUpdate()
        }
        .onScrollGeometryChange(for: CGFloat.self) { geo in
            geo.contentSize.height
        } action: { _, height in
            geometry.height = height
            guard let pending = pendingPrepend, height != pending.height else { return }
            pendingPrepend = nil
            PerfCounters.lastRestore = (pending.height, height)
            position.scrollTo(y: pending.offset + (height - pending.height))
        }
        .onChange(of: history.count) { scheduleWindowUpdate() }
        .accessibilityIdentifier("chat-content")
    }

    // MARK: - Drawn rows

    /// A row drew at `height`. One above the reader that changed (its item updated while it was a
    /// spacer) would move what they read: the offset follows it, summed over the pass and issued
    /// once (`updateWindow`) — never while they are at the bottom, where the pin keeps them.
    private func rowMeasured(_ id: Int, height: CGFloat) {
        guard windowing else { return }
        if windowBox.window.heights[id] == nil { PerfCounters.firstMeasures += 1 }
        if let old = windowBox.window.record(id, height: Double(height)), pendingPrepend == nil, !isAtBottom,
           let top = windowBox.window.top(of: id, in: timeline.rows.map(\.id), spacing: Self.rowSpacing,
                                          leading: Self.rowsLeading),
           top + old <= geometry.top {
            windowBox.shift += Double(height) - old
        }
        scheduleWindowUpdate()
    }

    /// The column's width, the full-width setting or the row choices changed: every row is drawn
    /// again (each reports a height that changed), then the window is worked out anew. The width is
    /// the column's own (capped unless full width), so a resize past the cap changes nothing.
    private func windowKeyChanged() {
        let column = min(max(windowBox.width - 56, 0), ChatColumn.maxWidth(fullWidth: chatFullWidth))
        let key = ChatWindow.Key(width: Double(column), options: timelineOptions)
        guard windowBox.window.reset(for: key) else { return }
        // Heights of rows not in the chat now are of the old width or choices: they go.
        windowBox.window.retain(only: Set(timeline.rows.map(\.id)), bound: 0)
        windowBox.drawAll()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { updateWindow() }
    }

    /// Another transcript, or the chat was cleared: item ids may be reused, so nothing kept by id
    /// still holds — times, heights, row choices.
    private func forgetRows() {
        timelineMemo.reset()
        windowBox.window.forgetAll()
        windowBox.drawAll()
        rowChoices.reset()
    }

    /// One update per run of the loop, however many rows measured meanwhile.
    private func scheduleWindowUpdate() {
        guard !windowBox.scheduled else { return }
        windowBox.scheduled = true
        DispatchQueue.main.async {
            windowBox.scheduled = false
            updateWindow()
        }
    }

    private func updateWindow() {
        guard windowing else {
            windowBox.drawAll()
            return
        }
        if windowBox.shift != 0, pendingPrepend == nil, !isAtBottom {
            position.scrollTo(y: geometry.offset + CGFloat(windowBox.shift))
        }
        windowBox.shift = 0
        let timeline = timeline
        let ids = timeline.rows.map(\.id)
        windowBox.window.retain(only: Set(ids))
        let visible = Double(max(windowBox.visibleHeight, 300))
        let drawn = windowBox.window.drawn(ids: ids, keep: windowBox.drawnIDs(ids), always: timeline.alwaysDrawn,
                                           spacing: Self.rowSpacing, leading: Self.rowsLeading,
                                           top: Double(geometry.top), height: visible,
                                           margin: visible * ChatWindowBox.margin)
        windowBox.apply(drawn: drawn, ids: ids, top: geometry.top, visible: CGFloat(visible))
        PerfCounters.windowMoves += 1
    }

    private func followTail() {
        guard isAtBottom else { return }
        scrollToBottom(animated: true)
    }

    /// Sending a message takes the reader to the bottom and keeps following, so their prompt,
    /// and the reply after it, land in view.
    private func jumpToBottom() {
        isAtBottom = true
        scrollToBottom(animated: true)
    }

    // MARK: - Paging

    /// A short live window (a conversation older than the ledger, or a fresh one) is topped
    /// up with the newest history, so the tab opens on its last few messages.
    private func fillIfShort() {
        guard history.isEmpty, !historyExhausted, chat.items.count < ChatHistory.pageSize else { return }
        loadOlder(opening: true)
    }

    /// The page just older than what is shown, prepended with the reader's place kept.
    private func loadOlder(opening: Bool = false) {
        guard !loadingHistory, !historyExhausted, let sid = session.claudeSessionID else { return }
        loadingHistory = true
        let epoch = clearEpoch
        let first = history.first ?? chat.items.first
        let cursor = first?.ts
        let cursorID = first?.id
        let base = model.sessions.supportDir
        let transcript = session.transcriptPath
        let tools = session.backend.isACP
        Task.detached(priority: .userInitiated) {
            let page = ChatHistory.page(
                base: base, session: sid, transcriptPath: transcript, before: cursor, tools: tools)
            await MainActor.run {
                guard epoch == clearEpoch else { return }   // cleared meanwhile: this page is from before the cut
                loadingHistory = false
                // No transcript yet (claude hasn't written it): not the end, just not ready.
                if !page.hasMore, transcript != nil {
                    pagingEnd.reached(before: page.items.first?.id ?? cursorID)
                } else {
                    pagingEnd.reset()
                }
                guard !page.items.isEmpty else { return }
                if opening {
                    history = page.items + history
                    scrollToBottom(animated: false)
                } else {
                    // The SwiftUI column restores the reader by this; the table keeps their place itself.
                    if !Self.tableAllowed { pendingPrepend = (geometry.offset, geometry.height) }
                    history = page.items + history
                    PerfCounters.pageLoads += 1
                }
                // The live window follows the history from here on: everything after its newest item.
                model.sessions.setChatAnchor(session.id, ts: history.last?.ts)
                dropHistoryIfFollowing()
            }
        }
    }

    /// Back at the bottom, following the tail: the paged-in history goes, and the live window
    /// returns to the newest page (an anchored one grows, and its reads get dearer, with every
    /// message). Scrolling up pages it back in.
    private func dropHistoryIfFollowing() {
        // Only after a good while at the bottom: a reader going back and forth across the seam of a
        // page they paged in is not done with it, and each drop made the next scroll up read, draw
        // and measure that page again.
        guard let since = geometry.atBottomSince,
              Date().timeIntervalSince(since) >= Self.historyDropDwell else { return }
        guard ChatHistory.shouldDropHistory(historyCount: history.count, liveCount: chat.items.count,
                                            atBottom: isAtBottom,
                                            paging: loadingHistory || pendingPrepend != nil) else { return }
        history = []
        PerfCounters.historyDrops += 1
        pagingEnd.reset()
        model.sessions.setChatAnchor(session.id, ts: nil)
        scrollToBottom(animated: false)
    }

    /// How long the reader stays at the bottom before the paged-in history goes.
    private static let historyDropDwell: TimeInterval = 15

    /// Nothing older than what is shown now. Against the CURRENT first item: while no history is
    /// loaded that is the live window's, which slides as the agent writes.
    private var historyExhausted: Bool {
        pagingEnd.isReached(cursor: (history.first ?? chat.items.first)?.id)
    }

    /// The first thing shown is a clear notice: it is the beginning, and says so itself.
    private var startsAtClear: Bool {
        guard case let .notice(_, text, _)? = items.first else { return false }
        return text == ChatHistory.chatClearedNotice || text == ChatHistory.clearedNotice
    }

    /// "Beginning of conversation" once paging found nothing older (not while a page loads). The
    /// loading spinner is not a row here: see `loadingSpinner`.
    private var showsHistoryHeader: Bool { !loadingHistory && historyExhausted && !items.isEmpty && !startsAtClear }

    /// While an older page loads: a spinner in the column's top padding, over the content rather
    /// than a row in it. As a row it pushed everything below it down 34 pt the moment loading
    /// began, and the prepend restore (measured once the page lands) kept the reader there.
    @ViewBuilder private var loadingSpinner: some View {
        if loadingHistory {
            ProgressView().controlSize(.small).padding(.top, 3)
        }
    }

    @ViewBuilder private var jumpToLatest: some View {
        if !isAtBottom {
            Button {
                isAtBottom = true
                scrollToBottom(animated: true)
            } label: {
                Label("Jump to latest", systemImage: "arrow.down")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(accentStyle.onColor)
                    .padding(.horizontal, 14).padding(.vertical, 8)
                    .background(Rectangle().fill(accentStyle.color).shadow(radius: 6, y: 2))
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("chat-jump-to-latest")
            .padding(.bottom, 12)
        }
    }
}

/// `ChatView`'s scroll geometry, kept outside SwiftUI's state (see `ChatView.geometry`).
/// `ChatView`'s drawn-rows bookkeeping, outside SwiftUI's state: written as rows measure and as the
/// reader scrolls, read when the window is worked out.
@MainActor private final class ChatWindowBox {
    var window = ChatWindow()
    var visibleHeight: CGFloat = 0
    var width: CGFloat = 0
    var scheduled = false
    /// Height changes above the reader this pass, to keep them in place.
    var shift: Double = 0
    /// Each row's drawn flag; a row seen for the first time is drawn (it is not measured yet).
    private var flags: [Int: RowDrawFlag] = [:]
    /// The offsets the last window was worked out for (drawn `margin` screens each way).
    private var centre: (top: CGFloat, visible: CGFloat)?

    /// A row seen for the first time is drawn unless its height is known from before (a page
    /// paged in again): then it starts as its spacer, and the window draws it if it is near.
    func flag(_ id: Int) -> RowDrawFlag {
        if let flag = flags[id] { return flag }
        let flag = RowDrawFlag()
        flag.drawn = window.heights[id] == nil
        flags[id] = flag
        return flag
    }

    func drawnIDs(_ ids: [Int]) -> Set<Int> { Set(ids.filter { flags[$0]?.drawn ?? true }) }

    /// Screens drawn each way from where the window was worked out, and how far the reader moves
    /// before it is worked out again: small steps, each bringing in few rows, well ahead of them.
    static let margin: Double = 2.5
    static let step: CGFloat = 0.5

    /// Draw every row (a new width or choices, VoiceOver, windowing off). Once, until a window is
    /// worked out again.
    func drawAll() {
        guard !allDrawn else { return }
        for flag in flags.values { flag.set(true) }
        centre = nil
        allDrawn = true
    }
    private var allDrawn = false

    func apply(drawn: Set<Int>, ids: [Int], top: CGFloat, visible: CGFloat) {
        // Rows gone from the chat lose their flags now: one coming back is new, and drawn.
        if flags.count > ids.count {
            let shown = Set(ids)
            flags = flags.filter { shown.contains($0.key) }
        }
        for id in ids { flag(id).set(drawn.contains(id)) }
        centre = (top, visible)
        allDrawn = false
    }

    /// The reader moved a step from where the window was worked out (or none is).
    func nearsEdge(top: CGFloat) -> Bool {
        guard let centre else { return true }
        return abs(top - centre.top) > centre.visible * Self.step
    }
}

/// Whether one chat row is drawn as itself or as a spacer (`WindowedRow` reads it, nothing else).
@MainActor @Observable final class RowDrawFlag {
    var drawn = true
    func set(_ value: Bool) { if drawn != value { drawn = value } }
}

/// One chat row: itself, or — far from the reader, once measured — a clear spacer of exactly the
/// height it took. Reads its own flag, so a window move redraws only the rows it changes.
private struct WindowedRow<Content: View>: View {
    let flag: RowDrawFlag
    let box: ChatWindowBox
    let id: Int
    @ViewBuilder let content: () -> Content

    var body: some View {
        if !flag.drawn, let height = box.window.heights[id] {
            Color.clear.frame(height: height)
        } else {
            content()
        }
    }
}

private final class ScrollGeometryBox {
    /// Since when the reader has been at the bottom (nil: not there).
    var atBottomSince: Date?
    /// `visibleRect.minY`: where the reader is in the content (paging's "near the top").
    var top: CGFloat = 0
    /// The same place as `ScrollPosition.scrollTo(y:)` takes it: that call puts `y` at the scroll
    /// view's top edge, under the toolbar, so it is `top` plus the top content inset (measured on
    /// macOS 27: `scrollTo(y: 1000)` leaves `top` and `contentOffset.y` at 948 under a 52 pt inset).
    /// Restoring a prepend from `top` itself landed the reader that inset above where they were.
    var offset: CGFloat = 0
    var height: CGFloat = 0
}

/// The scroll geometry that decides "at the bottom" (the jump button, following the tail, pinning),
/// in one place so they cannot disagree.
private struct ScrollFit: Equatable {
    var visibleMaxY: CGFloat
    var contentHeight: CGFloat
    var containerHeight: CGFloat
    var insetBottom: CGFloat

    init(_ geo: ScrollGeometry) {
        visibleMaxY = geo.visibleRect.maxY
        contentHeight = geo.contentSize.height
        containerHeight = geo.containerSize.height
        insetBottom = geo.contentInsets.bottom
    }

    /// `visibleRect` is in content coordinates (`contentOffset` is not: on macOS it carries the
    /// toolbar's inset). Within 40 pt counts.
    var atBottom: Bool { visibleMaxY >= contentHeight - 40 }

    /// The content or the viewport changed size (not merely scrolled).
    func sizeChanged(to new: ScrollFit) -> Bool {
        contentHeight != new.contentHeight || containerHeight != new.containerHeight
            || insetBottom != new.insetBottom
    }
}

/// Where the reader is, both ways (`ScrollGeometryBox.top` / `.offset`).
private struct ScrollSpot: Equatable {
    var top: CGFloat
    var offset: CGFloat
}

/// "Beginning of conversation": paging found nothing older.
private struct ChatHistoryHeader: View {
    var body: some View {
        Text("Beginning of conversation")
            .font(.system(size: 11)).foregroundStyle(Theme.secondaryText)
            .frame(maxWidth: .infinity)
    }
}

private struct ChatEmptyState: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Nothing here yet.").font(.system(size: 14, weight: .medium))
            Text("Messages to and from this session show here.")
                .font(.system(size: 12.5))
                .foregroundStyle(Theme.secondaryText)
        }
        .padding(.top, 30)
    }
}

/// One row of the table (`ChatListView`): the view the SwiftUI column draws for it.
struct ChatListRowContent: View {
    let row: ChatListRow
    let session: AgentSession
    let turnTokensExpanded: Bool
    let toggleRun: (Int) -> Void

    var body: some View {
        switch row.content {
        case .header: ChatHistoryHeader()
        case .empty: ChatEmptyState()
        case let .day(ts): DayDivider(ts: ts)
        case let .item(item):
            ChatItemView(item: item, session: session, turnTokensExpanded: turnTokensExpanded).equatable()
        case let .run(id, items, open):
            ActivityRunRow(summary: ChatRows.summary(items), open: open) { toggleRun(id) }
        case let .working(since, liveOutput):
            WorkingRow(session: session, since: since, liveOutput: liveOutput)
        case .end: Color.clear.frame(height: 0)
        }
    }
}

// MARK: - Items

/// One chat row. Equatable on what it draws, so the app's 1s refresh (which touches the
/// session's status and activity fields) doesn't rebuild rows whose content is unchanged —
/// a rebuild clears any text the reader has selected, which made copying impossible.
private struct ChatItemView: View, Equatable {
    /// Not `@EnvironmentObject`: observing the model re-ran every row's body on every change of any
    /// tab (equatable or not, an observed object invalidates its views directly). A row needs the
    /// model only to answer a card; what it draws comes in as properties.
    @Environment(\.modelRef) private var modelRef
    let item: ChatItem
    let session: AgentSession
    /// Settings → Chat's turn tokens shown open (a usage row's starting state).
    var turnTokensExpanded = false

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.item == rhs.item && lhs.session.id == rhs.session.id
            && lhs.session.avatarColorHex == rhs.session.avatarColorHex
            && lhs.session.avatarSymbolName == rhs.session.avatarSymbolName
            && lhs.turnTokensExpanded == rhs.turnTokensExpanded
    }

    var body: some View {
        let _ = PerfCounters.countChatItemBody()
        content.environment(\.chatItemID, item.id)
    }

    @ViewBuilder private var content: some View {
        switch item {
        case let .prompt(_, text, source, ts):
            PromptBubble(text: text, source: source, ts: ts, cwd: session.cwd)
                .contextMenu { CopyButton(text: text) }
        case let .reply(_, text, ts):
            ReplyView(text: text, ts: ts, session: session)
                .contextMenu { CopyButton(text: text) }
        case let .ask(_, questions, _, open, answers):
            if open, AskDraft.usesOverlay(questions) {
                AskPendingRow(count: questions.count)
            } else if open {
                AskCard(questions: questions) { modelRef.model?.answerAsk(questions, answers: $0, for: session) }
            } else {
                AskSummary(questions: questions, answers: answers)
            }
        case let .needs(_, text, _, open):
            if open { NeedsCard(text: text, session: session) } else { EmptyView() }
        case let .notice(_, text, ts), let .hook(_, text, ts):
            NoticeLine(text: text, ts: ts)
                .contextMenu { CopyButton(text: text) }
        case let .tool(_, tool, _):
            ToolCard(tool: tool)
        case let .usage(id, tokens, _):
            TurnTokensFooter(tokens: tokens, expanded: turnTokensExpanded, choiceKey: "tokens:\(id)")
                .padding(.leading, ChatMetrics.avatar + 10)   // under the reply's text, not its avatar
        }
    }
}

/// Right-click → Copy: the whole message, whether or not any of it is selected.
private struct CopyButton: View {
    let text: String

    var body: some View {
        Button("Copy Message") { ChatClipboard.copy(text) }
    }
}

/// The chat's clipboard writes, in one place so every copy path agrees.
enum ChatClipboard {
    static func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    /// A table goes on the clipboard twice over: markdown as the plain text (a chat, an
    /// editor, a PR), tab-separated as tabular text (Numbers, Sheets, Excel take rows and
    /// columns from it). The pasting app picks the one it understands.
    static func copyTable(header: [String], rows: [[String]]) {
        let board = NSPasteboard.general
        board.clearContents()
        board.declareTypes([.string, .tabularText], owner: nil)
        board.setString(ChatMarkdown.markdown(header: header, rows: rows), forType: .string)
        board.setString(ChatMarkdown.tsv(header: header, rows: rows), forType: .tabularText)
    }
}

/// The copy control shared by messages and tables: an icon that turns into "✓ Copied" for a
/// moment after a click, so it's clear it worked without relying on colour. Its host decides
/// when it shows (on hover); once clicked it reports `copied` so the host keeps it visible
/// through the confirmation.
struct CopyControl: View {
    let label: String
    var help: String? = nil
    @Binding var copied: Bool
    let copy: () -> Void

    var body: some View {
        Button {
            copy()
            withAnimation(.easeOut(duration: 0.12)) { copied = true }
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                withAnimation(.easeOut(duration: 0.2)) { copied = false }
            }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: copied ? "checkmark" : "doc.on.doc")
                    .font(.system(size: 11, weight: .medium))
                if copied { Text("Copied").font(.system(size: 11, weight: .medium)) }
            }
            .foregroundStyle(copied ? Theme.checkGreen : Theme.secondaryText)
            .padding(.horizontal, 6)
            .frame(minWidth: 24, minHeight: 24)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(help ?? label)
        .accessibilityLabel(copied ? "Copied" : label)
    }
}

/// Shows its content on hover (and while a copy confirmation is up), fading rather than
/// appearing, and always present for VoiceOver. Hidden, it keeps its space — nothing shifts.
private struct HoverReveal: ViewModifier {
    let visible: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        content
            .opacity(visible ? 1 : 0)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.15), value: visible)
            .accessibilityHidden(false)
    }
}

extension View {
    fileprivate func revealed(when visible: Bool) -> some View { modifier(HoverReveal(visible: visible)) }

    /// `revealed(when:)` for a row's hover controls: shown while `flag` is on or `pinned` holds.
    /// The flag is read here, in the controls, and not in the row's body (`HoverFlag`).
    fileprivate func revealed(by flag: HoverFlag, or pinned: Bool) -> some View {
        modifier(FlagReveal(flag: flag, pinned: pinned))
    }
}

/// Whether the pointer is over a chat row. The row keeps one, `.onHover` writes it, and only the
/// controls it reveals read it (`revealed(by:or:)`), so a flip redraws those controls and never
/// the row. As the row's own `@State`, every flip re-ran the row's body — styling the whole
/// message again, which handed SwiftUI new text to measure and re-laid out the chat column. While
/// a chat scrolls under a still pointer, every row passing it flips twice.
///
/// Made with the row (an `@State` initial value), never on its first hover: made then, it wrote
/// the row's state, so every row that slid under a still pointer during a scroll re-ran its body
/// once. The initial value is evaluated again whenever the row's struct is rebuilt and SwiftUI
/// keeps the first, but a chat row is rebuilt only when its item changes (`ChatItemView` is
/// equatable), so the spare allocations are few and small.
@MainActor @Observable final class HoverFlag {
    var on = false

    init() { PerfCounters.hoverFlags += 1 }

    /// Writes only a change (an `@Observable` set notifies even when the value is the same).
    func set(_ hovering: Bool) { if on != hovering { on = hovering } }
}

private struct FlagReveal: ViewModifier {
    let flag: HoverFlag
    let pinned: Bool

    func body(content: Content) -> some View { content.revealed(when: flag.on || pinned) }
}

/// Chat text with the file paths in it made clickable, the way claude's own output is in a
/// terminal. The line (if the path named one) rides in the URL fragment for `AppModel.open`.
enum ChatText {
    /// `mentions` (group window only): lowercased member handle → its color. Each `@handle`
    /// that `GroupMention` would route on is drawn in that member's color (`@all` in accent).
    static func attributed(_ text: String, cwd: String, mentions: [String: Color] = [:],
                           accent: AccentStyle) -> AttributedString {
        // A message never changes once shown, and its styling (markdown, links found on disk) was
        // redone every time its row was drawn again: kept per text, cwd and accent.
        guard mentions.isEmpty else { return styled(text, cwd: cwd, mentions: mentions, accent: accent) }
        let key = "\(accent.choice)|\(accent.systemRevision)|\(cwd)|\(text)"
        if let kept = ChatTextCache.attributed(key) { return kept }
        let made = styled(text, cwd: cwd, mentions: mentions, accent: accent)
        ChatTextCache.keep(made, for: key)
        return made
    }

    private static func styled(_ text: String, cwd: String, mentions: [String: Color],
                               accent: AccentStyle) -> AttributedString {
        var attributed = AssistantText.styled(text, accent: accent)
        let plain = String(attributed.characters)
        if !mentions.isEmpty {
            for token in GroupMention.mentions(plain, names: Array(mentions.keys)) {
                let characters = attributed.characters
                guard let start = characters.index(characters.startIndex, offsetBy: token.offset,
                                                   limitedBy: characters.endIndex),
                      let end = characters.index(start, offsetBy: token.length,
                                                 limitedBy: characters.endIndex) else { continue }
                attributed[start..<end].foregroundColor = mentions[token.name.lowercased()] ?? accent.color
                attributed[start..<end].font = .system(size: 14, weight: .medium)
            }
        }
        for link in ChatLinks.detect(in: plain, cwd: cwd) {
            let characters = attributed.characters
            guard let start = characters.index(characters.startIndex, offsetBy: link.offset,
                                               limitedBy: characters.endIndex),
                  let end = characters.index(start, offsetBy: link.length,
                                             limitedBy: characters.endIndex) else { continue }
            var components = URLComponents(url: link.url, resolvingAgainstBaseURL: false)
            components?.fragment = link.line.map { "L\($0)" }
            guard let url = components?.url else { continue }
            attributed[start..<end].link = url
            attributed[start..<end].underlineStyle = .single
            attributed[start..<end].foregroundColor = accent.color
        }
        return attributed
    }
}

/// A chat message's body: its markdown blocks (`ChatMarkdown`) drawn as a reader expects —
/// tables as a grid, fenced code monospaced, headings bold, paragraphs as styled text with
/// file paths clickable. Each block stays selectable.
struct ChatMarkdownView: View {
    @Environment(\.accentStyle) private var accentStyle
    /// The chat item this message is (a Chat row), for keys of the reader's choices in it.
    @Environment(\.chatItemID) private var chatItemID
    let text: String
    let cwd: String
    var fontSize: CGFloat = 14
    /// Group window: member handles to color (see `ChatText.attributed`).
    var mentions: [String: Color] = [:]

    var body: some View {
        let blocks = ChatTextCache.blocks(text)
        VStack(alignment: .leading, spacing: 10) {
            ForEach(blocks.indices, id: \.self) { i in block(blocks[i], index: i) }
        }
    }

    @ViewBuilder private func block(_ block: ChatBlock, index: Int) -> some View {
        switch block {
        case let .paragraph(text):
            Text(ChatText.attributed(text, cwd: cwd, mentions: mentions, accent: accentStyle))
                .font(.system(size: fontSize))
                .lineSpacing(3)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
        case let .heading(level, text):
            Text(ChatText.attributed(text, cwd: cwd, accent: accentStyle))
                .font(.system(size: level <= 1 ? fontSize + 3 : fontSize + 1, weight: .semibold))
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
        case let .code(_, code):
            // Its scroller is an overlay one, whatever the system's style (`overlayHorizontalScroller`).
            ScrollView(.horizontal, showsIndicators: false) {
                Text(code)
                    .font(.system(size: fontSize - 1.5, design: .monospaced))
                    .textSelection(.enabled)
                    .fixedSize()
                    .padding(10)
                    .overlayHorizontalScroller()
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 8).fill(Theme.planCardBackground))
            .overlay(RoundedRectangle(cornerRadius: 8).stroke(Theme.bubbleBorder))
        case let .table(header, rows):
            ChatTableView(header: header, rows: rows, cwd: cwd, fontSize: fontSize,
                          offsetKey: chatItemID.map { "table:\($0):\(index)" })
        }
    }
}

/// A markdown table as a grid, with its own Copy (top-right, on hover) that puts the table
/// on the clipboard as markdown and as tab-separated rows for spreadsheets. Wider than the
/// message, it scrolls sideways and keeps its width; a cell wraps at `maxCellWidth`.
private struct ChatTableView: View {
    @Environment(\.accentStyle) private var accentStyle
    static let maxCellWidth: CGFloat = 360
    /// The trailing fade that says a wide table goes on.
    static let fadeWidth: CGFloat = 24

    let header: [String]
    let rows: [[String]]
    let cwd: String
    let fontSize: CGFloat

    @State private var hover = HoverFlag()
    @State private var copied = false
    @State private var moreToTheRight = false
    @Environment(\.openWindow) private var openWindow
    @Environment(\.chatOpenWindow) private var chatOpenWindow
    @Environment(\.chatRowChoices) private var choices
    /// Commands only (scrolling back to where the reader left it); where it is now goes to
    /// `ChatRowChoices.offsets`, so a table drawn again after a spell as a spacer comes back there.
    @State private var sideways = ScrollPosition(edge: .leading)

    /// Where its sideways offset is kept: by chat item and table, so two identical tables keep
    /// their own; nil outside a Chat row (nothing is kept).
    var offsetKey: String?

    var body: some View {
        // An overlay scroller, as a code block has, whatever the system's style: SwiftUI's own one
        // follows a legacy style (a mouse attached) and arrives a layout pass late, 17 pt taller,
        // which moved a reader 17 pt per wide table in a page loaded above them
        // (`overlayHorizontalScroller`).
        ScrollView(.horizontal, showsIndicators: false) {
            grid.overlayHorizontalScroller()
        }
        .scrollPosition(Binding(get: { sideways }, set: { _ in }))
        .onScrollGeometryChange(for: CGFloat.self) { $0.contentOffset.x } action: { _, x in
            if let offsetKey { choices?.offsets[offsetKey] = x }
        }
        .onAppear {
            if let offsetKey, let x = choices?.offsets[offsetKey], x > 0 { sideways.scrollTo(x: x) }
        }
        // Wider than the column and not scrolled to its end: say there is more, since there is no
        // scroller to. A Bool, so the state changes only when that flips, never per scroll frame.
        .onScrollGeometryChange(for: Bool.self) { geo in
            geo.contentSize.width > geo.containerSize.width + 1
                && geo.visibleRect.maxX < geo.contentSize.width - 1
        } action: { _, more in
            if moreToTheRight != more { moreToTheRight = more }
        }
        // Over the content, so it costs no layout: a fade into the card's own fill at the cut edge.
        // Inset 1 pt at the top so the card's border still runs past it, and by the scroller's
        // thickness at the bottom so it never covers the overlay scroller's end.
        .overlay(alignment: .trailing) {
            if moreToTheRight {
                LinearGradient(colors: [Theme.planCardBackground.opacity(0), Theme.planCardBackground],
                               startPoint: .leading, endPoint: .trailing)
                    .frame(width: Self.fadeWidth)
                    .padding(.top, 1)
                    .padding(.bottom, OverlayScrollerView.thickness)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
        .accessibilityIdentifier("chat-table-scroll")
        // Floats over the table's corner on a material pill, so it reads over any cell.
        .overlay(alignment: .topTrailing) {
            CopyControl(label: "Copy table",
                        help: "Copy table — pastes as a table in editors and as rows and columns in a spreadsheet",
                        copied: $copied, copy: copy)
                .background(Rectangle().fill(.regularMaterial))
                .overlay(Rectangle().stroke(Theme.bubbleBorder))
                .padding(6)
                .revealed(by: hover, or: copied)
        }
        .contentShape(Rectangle())
        .onHover { hover.set($0) }
        .contextMenu {
            Button("Copy Table", action: copy)
            Button("Open in Window") {
                (chatOpenWindow ?? openWindow)(id: ExpandedMessage.windowID,
                           value: ExpandedMessage(text: ChatMarkdown.markdown(header: header, rows: rows),
                                                  cwd: cwd, title: "Table"))
            }
        }
    }

    private var grid: some View {
        Grid(alignment: .topLeading, horizontalSpacing: 14, verticalSpacing: 7) {
            GridRow {
                ForEach(header.indices, id: \.self) { c in cell(header[c], bold: true) }
            }
            Divider().gridCellUnsizedAxes(.horizontal)
            ForEach(rows.indices, id: \.self) { r in
                GridRow {
                    ForEach(rows[r].indices, id: \.self) { c in cell(rows[r][c]) }
                }
                if r < rows.count - 1 { Divider().opacity(0.5).gridCellUnsizedAxes(.horizontal) }
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 10)
        .background(RoundedRectangle(cornerRadius: 8).fill(Theme.planCardBackground))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(Theme.bubbleBorder))
    }

    private func copy() { ChatClipboard.copyTable(header: header, rows: rows) }

    private func cell(_ text: String, bold: Bool = false) -> some View {
        CappedWidth(cap: Self.maxCellWidth) {
            Text(ChatText.attributed(text, cwd: cwd, accent: accentStyle))
                .font(.system(size: fontSize - 1))
                .fontWeight(bold ? .semibold : .regular)
                // Each cell its own selection, as each paragraph is; Copy table takes the grid.
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

/// Offers its one child at most `cap` points of width, whatever it is offered, so a table cell
/// wraps at `cap` even inside a horizontal ScrollView (which offers no width at all) and a
/// short cell stays as narrow as its text.
struct CappedWidth: Layout {
    let cap: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let child = subviews.first else { return .zero }
        return child.sizeThatFits(ProposedViewSize(width: min(proposal.width ?? cap, cap), height: nil))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews.first?.place(at: bounds.origin, proposal: ProposedViewSize(width: bounds.width, height: nil))
    }
}

/// "3 tool calls · 1 failed" — a folded run of activity (Show tool calls off). Click opens it
/// inline; the Activity panel has them all.
private struct ActivityRunRow: View {
    let summary: String
    let open: Bool
    let toggle: () -> Void

    var body: some View {
        Button(action: toggle) {
            HStack(spacing: 6) {
                Image(systemName: "chevron.right")
                    .font(.system(size: 9, weight: .semibold))
                    .rotationEffect(.degrees(open ? 90 : 0))
                Image(systemName: "wrench.and.screwdriver").font(.system(size: 11))
                Text(summary).font(.system(size: 12))
                Spacer(minLength: 0)
            }
            .foregroundStyle(Theme.secondaryText)
            .padding(.horizontal, 10).padding(.vertical, 5)
            .background(Capsule().fill(Theme.chipBackground))
            .fixedSize()
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .padding(.leading, 34)
        .help(open ? "Hide these calls" : "Show these calls")
        .accessibilityIdentifier("chat-activity-run")
    }
}

/// A harness notice (a background task ended): plain muted text, not a bubble — nobody in
/// the conversation said it.
private struct NoticeLine: View {
    let text: String
    let ts: String

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(text)
                .font(.system(size: 12.5))
                .foregroundStyle(Theme.secondaryText)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
            Text(ChatTime.short(ts)).font(.system(size: 11)).foregroundStyle(Theme.secondaryText.opacity(0.7))
                .help(ChatTime.full(ts))
            Spacer(minLength: 0)
        }
        .padding(.leading, 34)
    }
}

/// The human's message, right-aligned. Shared with the group window.
struct PromptBubble: View {
    @Environment(\.accentStyle) private var accentStyle
    let text: String
    let source: String?
    let ts: String
    let cwd: String
    var mentions: [String: Color] = [:]

    var body: some View {
        let _ = PerfCounters.countRowBody()
        HStack {
            Spacer(minLength: 80)
            VStack(alignment: .trailing, spacing: 4) {
                ChatMarkdownView(text: text, cwd: cwd, mentions: mentions)
                    .foregroundStyle(Theme.primaryText)
                    .padding(.horizontal, 13).padding(.vertical, 9)
                    .background(UnevenRoundedRectangle(topLeadingRadius: 14, bottomLeadingRadius: 14,
                                                       bottomTrailingRadius: 4, topTrailingRadius: 14)
                        .fill(accentStyle.promptBackground))
                HStack(spacing: 4) {
                    CopyControl(label: "Copy message", copied: $copied) { ChatClipboard.copy(text) }
                        .revealed(by: hover, or: copied)
                    Text(meta).font(.system(size: 11)).foregroundStyle(Theme.secondaryText)
                        .help(ChatTime.full(ts))
                }
                .frame(height: 18)
            }
        }
        .contentShape(Rectangle())
        .onHover { hover.set($0) }
    }

    @State private var hover = HoverFlag()
    @State private var copied = false

    private var meta: String {
        let time = ChatTime.short(ts)
        guard let source else { return time }
        return "\(time) · sent by Admiral (\(source))"
    }
}

/// An agent's message: avatar, (in a group) the author's name, the time, then the text.
/// Shared with the group window, which passes the author's snapshotted look and name.
struct ReplyView: View {
    let text: String
    let ts: String
    let avatar: Avatar
    var name: String? = nil
    let cwd: String
    var mentions: [String: Color] = [:]
    var windowTitle: String = "Message"

    init(text: String, ts: String, session: AgentSession) {
        self.init(text: text, ts: ts, avatar: Avatar(session: session, size: ChatMetrics.avatar, showsAttention: false),
                  cwd: session.cwd, windowTitle: session.displayTitle)
    }

    init(text: String, ts: String, avatar: Avatar, name: String? = nil, cwd: String,
         mentions: [String: Color] = [:], windowTitle: String = "Message") {
        self.text = text; self.ts = ts; self.avatar = avatar; self.name = name
        self.cwd = cwd; self.mentions = mentions; self.windowTitle = windowTitle
    }

    @Environment(\.openWindow) private var openWindow
    @Environment(\.chatOpenWindow) private var chatOpenWindow
    @Environment(\.chatControlsRevealed) private var controlsRevealed
    @State private var hover = HoverFlag()
    @State private var copied = false

    var body: some View {
        let _ = PerfCounters.countRowBody()
        HStack(alignment: .top, spacing: 10) {
            avatar
            VStack(alignment: .leading, spacing: 3) {
                // The copy control rides the timestamp line, so it costs no height.
                HStack(spacing: 4) {
                    if let name {
                        Text(name).font(.system(size: 12, weight: .semibold)).foregroundStyle(Theme.primaryText)
                            .lineLimit(1).padding(.trailing, 2)
                    }
                    Text(ChatTime.short(ts)).font(.system(size: 11)).foregroundStyle(Theme.secondaryText)
                        .help(ChatTime.full(ts))
                    CopyControl(label: "Copy message", copied: $copied) { ChatClipboard.copy(text) }
                        .revealed(by: hover, or: copied || controlsRevealed)
                    Button {
                        (chatOpenWindow ?? openWindow)(id: ExpandedMessage.windowID,
                                   value: ExpandedMessage(text: text, cwd: cwd, title: windowTitle))
                    } label: {
                        Image(systemName: "arrow.up.left.and.arrow.down.right").font(.system(size: 10.5))
                            .foregroundStyle(Theme.secondaryText)
                    }
                    .buttonStyle(.plain)
                    .help("Expand — open this message in its own window")
                    .accessibilityIdentifier("message-expand")
                    .revealed(by: hover, or: copied || controlsRevealed)
                }
                .frame(height: 18)
                ChatMarkdownView(text: text, cwd: cwd, mentions: mentions)
                    .foregroundStyle(Theme.primaryText)
            }
            Spacer(minLength: 0)
        }
        .contentShape(Rectangle())
        .onHover { hover.set($0) }
    }
}

/// The chat's shared measurements, so the group window can't drift from them.
enum ChatMetrics {
    /// The sidebar's own avatar (same rounded square, same gradient), at chat size.
    static let avatar: CGFloat = 24
}

private struct SessionAvatarDot: View {
    let session: AgentSession

    var body: some View { Avatar(session: session, size: ChatMetrics.avatar, showsAttention: false) }
}

/// The working capsule's own content: the pulse, a label, and the elapsed time.
struct WorkingCapsule<Label: View>: View {
    let elapsed: String?
    @ViewBuilder let label: Label

    var body: some View {
        HStack(spacing: 8) {
            PulseDot()
            label
            if let elapsed {
                Text(elapsed).font(.system(size: 11.5).monospacedDigit()).foregroundStyle(Theme.secondaryText)
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 6)
        .background(Rectangle().fill(Theme.chipBackground))
    }
}

private struct WorkingRow: View {
    @EnvironmentObject var model: AppModel
    let session: AgentSession
    let since: String?
    /// An ACP tab's running command's latest output lines, shown under the capsule.
    var liveOutput: String? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 10) {
                SessionAvatarDot(session: session)
                TimelineView(.periodic(from: .now, by: 1)) { context in
                    WorkingCapsule(elapsed: elapsed(at: context.date)) {
                        Text("Working…").font(.system(size: 13)).foregroundStyle(Theme.secondaryText)
                    }
                }
                .help(currentAction)
                Spacer(minLength: 0)
            }
            .accessibilityIdentifier("chat-working")
            if let liveOutput { ToolLiveTail(text: liveOutput) }
        }
    }

    /// The last tool call in the transcript — the hover detail, never a message. Found when the
    /// conversation is read (`Conversation.lastToolAction`), not on every draw.
    private var currentAction: String {
        model.sessions.conversations[session.id]?.lastToolAction ?? "Working"
    }

    private func elapsed(at now: Date) -> String? {
        guard let since, let start = ChatTime.date(since) else { return nil }
        return GroupWorkingWords.elapsedLabel(Int(now.timeIntervalSince(start)))
    }
}

// MARK: - Needs you

/// Questions from the bridge's AskUserQuestion mirror. Pick, then Submit: the answers go in
/// as the next prompt, and that prompt closes the card. Shared with the group window, which
/// shows a member's question with this same card.
struct AskCard: View {
    let questions: [AskQuestion]
    /// The answers, one per question (multi-select joined with ", ").
    let onSubmit: ([String]) -> Void
    /// Left inset: the tab's card sits under the agent's reply text; the group's under its own
    /// name row, which already has the avatar column.
    var leading: CGFloat = 34

    @State private var draft: AskDraft
    /// In a Chat row, the draft is also kept by item (`ChatRowChoices.askDrafts`): the table reuses
    /// a row's view once it scrolls away, and the card comes back with what was picked and typed.
    @Environment(\.chatRowChoices) private var choices
    @Environment(\.chatItemID) private var chatItemID

    init(questions: [AskQuestion], onSubmit: @escaping ([String]) -> Void, leading: CGFloat = 34) {
        self.questions = questions
        self.onSubmit = onSubmit
        self.leading = leading
        _draft = State(initialValue: AskDraft(questions: questions))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            CardHeader(title: questions.count > 1 ? "\(questions.count) questions" : "Question")
            VStack(alignment: .leading, spacing: 16) {
                ForEach(questions.indices, id: \.self) { AskQuestionView(draft: $draft, index: $0) }
                HStack {
                    Spacer()
                    Button("Submit answers") { onSubmit(draft.answers) }
                        .buttonStyle(.accentProminent)
                        .disabled(!draft.isComplete)
                        .keyboardShortcut(.return, modifiers: .command)
                        .accessibilityIdentifier("ask-submit")
                }
            }
            .padding(12)
        }
        .background(RoundedRectangle(cornerRadius: 10).fill(Theme.planCardBackground))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(Theme.bubbleBorder))
        .clipShape(RoundedRectangle(cornerRadius: 10))
        .padding(.leading, leading)
        .accessibilityIdentifier("ask-card")
        .onAppear {
            if let chatItemID, let kept = choices?.askDrafts[chatItemID], kept.questions == questions { draft = kept }
        }
        .onChange(of: draft) { if let chatItemID { choices?.askDrafts[chatItemID] = draft } }
    }
}

/// One question of an `AskCard`: header chip, text, its options and the Other field, all
/// reading and writing the shared `AskDraft` so the card and the overlay stay in step.
struct AskQuestionView: View {
    @Environment(\.accentStyle) private var accentStyle
    @Binding var draft: AskDraft
    let index: Int

    var body: some View {
        let q = index
        let question = draft.questions[q]
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                if !question.header.isEmpty {
                    Text(question.header.uppercased())
                        .font(.system(size: 10, weight: .semibold)).tracking(0.4)
                        .foregroundStyle(Theme.secondaryText)
                        .padding(.horizontal, 7).padding(.vertical, 3)
                        .background(Rectangle().fill(Theme.chipBackground))
                }
                if question.multiSelect {
                    Text("Pick any").font(.system(size: 11)).foregroundStyle(Theme.secondaryText)
                }
            }
            Text(question.question).font(.system(size: 14, weight: .medium))
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
            if let detail = question.detail, !detail.isEmpty {
                Text(detail).font(.system(size: 12.5)).foregroundStyle(Theme.secondaryText)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
            ForEach(question.options.indices, id: \.self) { o in
                option(q, o, question.options[o], multi: question.multiSelect)
            }
            TextField("Other — type your own answer",
                      text: Binding(get: { draft.otherText(q) }, set: { draft.setOther(q, $0) }))
                .textFieldStyle(.roundedBorder)
                .font(.system(size: 13))
        }
    }

    private func option(_ q: Int, _ o: Int, _ option: AskOption, multi: Bool) -> some View {
        let selected = draft.isPicked(q, o)
        return Button { draft.toggle(q, o) } label: {
            HStack(alignment: .top, spacing: 9) {
                Image(systemName: multi ? (selected ? "checkmark.square.fill" : "square")
                                        : (selected ? "largecircle.fill.circle" : "circle"))
                    .font(.system(size: 14))
                    .foregroundStyle(selected ? accentStyle.color : Theme.secondaryText)
                VStack(alignment: .leading, spacing: 2) {
                    Text(option.label).font(.system(size: 13, weight: .medium)).foregroundStyle(Theme.primaryText)
                    if let description = option.description, !description.isEmpty {
                        Text(description).font(.system(size: 12)).foregroundStyle(Theme.secondaryText)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if let preview = option.preview, !preview.isEmpty {
                        Text(preview).font(.system(size: 11.5, design: .monospaced))
                            .foregroundStyle(Theme.primaryText)
                            .padding(8)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(RoundedRectangle(cornerRadius: 6).fill(Theme.contentBackground))
                    }
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 10).padding(.vertical, 8)
            .background(RoundedRectangle(cornerRadius: 8)
                .fill(selected ? accentStyle.color.opacity(0.1) : Theme.bubbleBackground))
            .overlay(RoundedRectangle(cornerRadius: 8).stroke(selected ? accentStyle.color : Theme.bubbleBorder))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

/// The inline place of a question the overlay is asking: one line, not a second form.
private struct AskPendingRow: View {
    let count: Int

    var body: some View {
        HStack(spacing: 6) {
            Circle().fill(Theme.attention).frame(width: 6, height: 6)
            Text("\(count) questions — answering above the composer")
                .foregroundStyle(Theme.secondaryText)
        }
        .font(.system(size: 11.5))
        .padding(.leading, 34)
        .accessibilityIdentifier("ask-pending")
    }
}

/// An answered (or closed) question: each question in full — wrapping, selectable — after its
/// header as a small chip. The header alone is a ≤12-character label, never
/// the question.
struct AskSummary: View {
    let questions: [AskQuestion]
    var answers: [String]? = nil
    var leading: CGFloat = 34

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: "checkmark.circle.fill").foregroundStyle(Theme.checkGreen)
                Text(questions.count > 1 ? "Asked \(questions.count) questions" : "Asked")
                    .foregroundStyle(Theme.secondaryText)
            }
            ForEach(questions.indices, id: \.self) { i in
                let q = questions[i]
                VStack(alignment: .leading, spacing: 2) {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        if !q.header.isEmpty {
                            Text(q.header.uppercased())
                                .font(.system(size: 9.5, weight: .semibold)).tracking(0.4)
                                .foregroundStyle(Theme.secondaryText)
                                .padding(.horizontal, 5).padding(.vertical, 2)
                                .background(Rectangle().fill(Theme.chipBackground))
                                .fixedSize()
                        }
                        Text(q.question)
                            .foregroundStyle(Theme.primaryText)
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if let detail = q.detail, !detail.isEmpty {
                        Text(detail)
                            .foregroundStyle(Theme.secondaryText)
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    // The recorded answer (a ledger `.answered`), when the card was answered here.
                    if let answers, answers.count == questions.count {
                        Text("→ " + (answers[i].isEmpty ? "(no answer)" : answers[i]))
                            .foregroundStyle(Theme.secondaryText)
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(.leading, 20)
            }
        }
        .font(.system(size: 11.5))
        .padding(.leading, leading)
        .accessibilityIdentifier("ask-summary")
    }
}

private struct NeedsCard: View {
    @EnvironmentObject var model: AppModel
    let text: String
    let session: AgentSession

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            CardHeader(title: "Needs you · permission")
            VStack(alignment: .leading, spacing: 10) {
                Text(text).font(.system(size: 13.5)).fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 8) {
                    Button("Allow") { model.allowPermission(session) }
                        .buttonStyle(.accentProminent)
                    Button("Deny") { model.interrupt(session) }
                    // An ACP tab has no terminal to open.
                    if !session.backend.isACP {
                        Button("Open in terminal") { model.setViewMode(.terminal, for: session) }
                            .buttonStyle(.link)
                    }
                }
            }
            .padding(12)
        }
        .background(RoundedRectangle(cornerRadius: 10).fill(Theme.planCardBackground))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(Theme.bubbleBorder))
        .clipShape(RoundedRectangle(cornerRadius: 10))
        .padding(.leading, 34)
        .accessibilityIdentifier("needs-card")
    }
}

private struct CardHeader: View {
    let title: String

    var body: some View {
        HStack(spacing: 6) {
            Circle().fill(Theme.attention).frame(width: 6, height: 6)
            Text(title).font(.system(size: 11.5, weight: .semibold)).foregroundStyle(Theme.attention)
            Spacer()
        }
        .padding(.horizontal, 12).padding(.vertical, 7)
        .background(Theme.planCardHeader)
    }
}

// MARK: - Composer

/// Types into the session exactly as the terminal prompt would take it: Enter sends,
/// Shift+Enter is a newline, files dropped or attached ride along as escaped paths, and
/// while the agent works the send button becomes Stop (Esc).
struct ChatComposer: View {
    @Environment(\.accentStyle) private var accentStyle
    @EnvironmentObject var model: AppModel
    let session: AgentSession
    let isWorking: Bool
    /// A question overlay is up: Return must not send under it (⌘Return belongs to the overlay).
    var overlayAskOpen = false
    /// Called after a send — the chat scrolls to the bottom to show it.
    var onSend: () -> Void = {}
    /// Probe only: the composer starts with this text (e.g. "/" to open the command menu).
    var initialText: String = ""
    /// Probe only: the `@` menu lists these instead of asking the agent's runner.
    var probeFiles: [String]? = nil

    @State private var text = ""
    @State private var attachments: [String] = []
    /// An ACP option the agent refused, until the next pick.
    @State private var optionError: String?
    /// The highlighted row of whichever menu is open (`/` or `@` — never both).
    @State private var menuSelection = 0
    /// The text Esc closed the open menu on; it stays closed until the text changes.
    @State private var menuDismissedText: String?
    /// The agent's files for the open `@` query, fetched once per open.
    @State private var fileList: AcpFileListState = .idle
    /// The tab the in-flight listing was asked for: a result for any other tab is dropped.
    @State private var fileListTab: UUID?
    /// Every file any listing on this tab returned: what a sent `@path` is checked against.
    @State private var knownFiles: Set<String> = []
    @FocusState private var focused: Bool

    private var hasContent: Bool {
        !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !attachments.isEmpty
    }

    private var slashCandidates: [AcpCommandInfo] {
        guard session.backend.isACP, text != menuDismissedText,
              let partial = SlashCommandPicker.query(in: text) else { return [] }
        return SlashCommandPicker.candidates(partial, commands: session.acpCommands)
    }

    private var slashOpen: Bool { !slashCandidates.isEmpty }

    /// The `@` query, on an ACP tab, when the `/` menu's text shape is not the one typed.
    private var fileQuery: FileMentionPicker.Query? {
        guard session.backend.isACP, SlashCommandPicker.query(in: text) == nil else { return nil }
        return FileMentionPicker.query(in: text)
    }

    /// The `@` menu, when it shows: a notice while loading / with no list, else the matches
    /// (none = closed).
    private var fileMenu: AcpFileMenuContent? {
        guard text != menuDismissedText, let query = fileQuery else { return nil }
        switch fileList {
        case .idle, .loading: return .loading
        case .unavailable: return .unavailable
        case let .loaded(files):
            let matches = FileMentionPicker.candidates(query.partial, files: files)
            return matches.isEmpty ? nil : .files(matches)
        }
    }

    /// The files the keys move through and accept (a notice row takes no keys).
    private var fileCandidates: [String] {
        if case let .files(files) = fileMenu { files } else { [] }
    }

    private var menuRowCount: Int { slashOpen ? slashCandidates.count : fileCandidates.count }

    /// "Loading files…" is up: Return / Tab mean "pick", so they wait instead of sending a
    /// half-typed `@` (the permanent "unavailable" notice still lets Return send).
    private var fileMenuLoading: Bool { fileMenu == .loading }

    /// The hint of the command whose "/name " is the whole text, shown after it.
    private var slashHint: String? {
        guard session.backend.isACP else { return nil }
        return session.acpCommands.first { $0.hint != nil && text == SlashCommandPicker.insert($0) }?.hint
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let optionError { AcpOptionErrorCaption(text: optionError) }
            if !attachments.isEmpty { chips }
            ZStack(alignment: .topLeading) {
                if text.isEmpty {
                    Text("Message \(session.displayTitle) — drop files, / commands, @ files")
                        .font(.system(size: 14)).foregroundStyle(Theme.secondaryText)
                        .padding(.top, 1).padding(.leading, 5)
                        .allowsHitTesting(false)
                } else if let slashHint {
                    (Text(text).foregroundColor(.clear) + Text(slashHint).foregroundColor(Theme.secondaryText))
                        .font(.system(size: 14))
                        .padding(.top, 1).padding(.leading, 5)
                        .allowsHitTesting(false)
                }
                TextEditor(text: $text)
                    .font(.system(size: 14))
                    .scrollContentBackground(.hidden)
                    .frame(minHeight: 22, maxHeight: 160)
                    .fixedSize(horizontal: false, vertical: true)
                    .focused($focused)
                    .onKeyPress(.return, phases: .down) { press in
                        if menuRowCount > 0 { acceptMenu(); return .handled }
                        if fileMenuLoading { return .handled }
                        if overlayAskOpen, press.modifiers.contains(.command) { return .handled }
                        if press.modifiers.contains(.shift) || press.modifiers.contains(.option) { return .ignored }
                        send()
                        return .handled
                    }
                    .onKeyPress(.tab) {
                        if menuRowCount > 0 { acceptMenu(); return .handled }
                        return fileMenuLoading ? .handled : .ignored
                    }
                    .onKeyPress(.upArrow) { moveMenu(-1) }
                    .onKeyPress(.downArrow) { moveMenu(1) }
                    .onKeyPress(.escape) {
                        if slashOpen || fileMenu != nil { menuDismissedText = text; return .handled }
                        guard text.isEmpty, isWorking else { return .ignored }
                        model.interrupt(session)
                        return .handled
                    }
                    .accessibilityIdentifier("chat-input")
            }
            HStack(spacing: 6) {
                Button(action: attach) { Image(systemName: "plus") }
                    .buttonStyle(.plain).foregroundStyle(Theme.secondaryText)
                    .help("Attach files")
                if session.backend.isACP {
                    AcpOptionChips(session: session) { optionError = $0 }
                }
                ComposerHint(isWorking: isWorking)
                Spacer()
                ComposerSendButton(stop: isWorking && !hasContent, hasContent: hasContent, isWorking: isWorking,
                                   onStop: { model.interrupt(session) }, onSend: send)
            }
        }
        .composerBox(focused: focused || slashOpen || fileMenu != nil, accent: accentStyle.color)
        // Anchored above the box: a zero-height strip on its top edge, the list hanging up from it.
        .overlay(alignment: .top) {
            if slashOpen {
                Color.clear.frame(maxWidth: .infinity).frame(height: 0)
                    .overlay(alignment: .bottom) {
                        AcpSlashMenu(candidates: slashCandidates,
                                     selection: min(menuSelection, slashCandidates.count - 1)) { acceptMenu($0) }
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(.bottom, 6)
                    }
            } else if let fileMenu {
                Color.clear.frame(maxWidth: .infinity).frame(height: 0)
                    .overlay(alignment: .bottom) {
                        AcpFileMenu(content: fileMenu,
                                    selection: min(menuSelection, max(fileCandidates.count - 1, 0))) { acceptMenu($0) }
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(.bottom, 6)
                    }
            }
        }
        .composerColumn()
        .dropDestination(for: URL.self) { urls, _ in
            let files = urls.filter(\.isFileURL).map(\.path)
            attachments.append(contentsOf: files)
            return !files.isEmpty
        }
        .onAppear {
            let saved = model.composerDrafts.draft(for: session.id)
            // A non-empty initialText is probe-only and wins over a saved draft.
            text = initialText.isEmpty ? saved.text : initialText
            attachments = saved.attachments
            focused = true
        }
        .onChange(of: text) { menuSelection = 0; saveDraft() }
        .onChange(of: attachments) { saveDraft() }
        .onChange(of: fileQuery != nil) { _, open in open ? loadFiles() : (fileList = .idle) }
        .onChange(of: session.id) { _, new in
            text = ""; attachments = []; optionError = nil; menuDismissedText = nil; focused = true
            fileList = .idle; fileListTab = nil; knownFiles = []
            let saved = model.composerDrafts.draft(for: new)
            text = saved.text; attachments = saved.attachments
        }
    }

    private func moveMenu(_ delta: Int) -> KeyPress.Result {
        let count = menuRowCount
        guard count > 0 else { return .ignored }
        menuSelection = GroupMentionPicker.move(min(menuSelection, count - 1), by: delta, count: count)
        return .handled
    }

    /// Return / Tab / a click on the open menu's row.
    private func acceptMenu(_ index: Int? = nil) {
        let count = menuRowCount
        guard count > 0 else { return }
        let i = min(index ?? menuSelection, count - 1)
        if slashOpen {
            text = SlashCommandPicker.insert(slashCandidates[i])
        } else if let query = fileQuery {
            text = FileMentionPicker.insert(fileCandidates[i], into: text, at: query)
        }
    }

    /// The `@` menu opened: list the agent's files (the manager caches them briefly), keeping
    /// every path seen so a sent `@path` is recognised.
    private func loadFiles() {
        fileList = .loading
        let tab = session
        fileListTab = tab.id
        let probeFiles = probeFiles
        Task {
            let files = if let probeFiles { probeFiles } else { await model.acpFiles(tab) }
            // Closed meanwhile, or the composer moved to another tab (whose own load may be running).
            guard fileList == .loading, fileListTab == tab.id else { return }
            if let files {
                fileList = .loaded(files)
                knownFiles.formUnion(files)
            } else {
                fileList = .unavailable
            }
        }
    }

    private var chips: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(attachments, id: \.self) { path in
                    HStack(spacing: 4) {
                        Text((path as NSString).abbreviatingWithTildeInPath)
                            .font(.system(size: 11.5, design: .monospaced)).lineLimit(1)
                        Button { attachments.removeAll { $0 == path } } label: { Image(systemName: "xmark") }
                            .buttonStyle(.plain).font(.system(size: 9, weight: .bold))
                    }
                    .foregroundStyle(Theme.secondaryText)
                    .padding(.horizontal, 8).padding(.vertical, 4)
                    .background(Rectangle().fill(Theme.chipBackground))
                }
            }
        }
    }

    private func saveDraft() {
        model.composerDrafts.set(ComposerDraft(text: text, attachments: attachments), for: session.id)
    }

    private func send() {
        guard hasContent else { return }
        let mentions = session.backend.isACP ? FileMentionPicker.mentions(in: text, files: knownFiles) : []
        model.sendChat(text, attachments: attachments, mentions: mentions, to: session)
        text = ""
        attachments = []
        onSend()
    }

    private func attach() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = true
        panel.directoryURL = URL(fileURLWithPath: session.cwd)
        if panel.runModal() == .OK { attachments.append(contentsOf: panel.urls.map(\.path)) }
    }
}

/// The composer's box: padding, radius, the accent border while focused, the reading width.
/// Shared by the tab and group composers so the two can't drift.
extension View {
    func composerChrome(focused: Bool, accent: Color) -> some View {
        composerBox(focused: focused, accent: accent).composerColumn()
    }

    /// The box itself.
    func composerBox(focused: Bool, accent: Color) -> some View {
        padding(.horizontal, 10).padding(.vertical, 8)
            .background(RoundedRectangle(cornerRadius: 12).fill(Theme.bubbleBackground))
            .overlay(RoundedRectangle(cornerRadius: 12).stroke(focused ? accent : Theme.bubbleBorder))
    }

    /// Where the box sits: the timeline's reading width and margins.
    func composerColumn() -> some View {
        chatColumnWidth()
            .frame(maxWidth: .infinity)
            .padding(.horizontal, 28).padding(.top, 6).padding(.bottom, 10)
    }
}

struct ComposerHint: View {
    let isWorking: Bool

    var body: some View {
        // One line, first to give way: squeezed by a row of option chips, a wrapping hint
        // stood one character wide and stretched the whole composer.
        Text(isWorking ? "↵ queue · ⇧↵ newline · esc interrupt" : "↵ send · ⇧↵ newline")
            .font(.system(size: 11)).foregroundStyle(Theme.secondaryText)
            .lineLimit(1).truncationMode(.tail)
            .layoutPriority(-1)
    }
}

/// Send, or Stop while the agent works and nothing is typed.
struct ComposerSendButton: View {
    @Environment(\.accentStyle) private var accentStyle
    let stop: Bool
    let hasContent: Bool
    let isWorking: Bool
    let onStop: () -> Void
    let onSend: () -> Void

    var body: some View {
        if stop {
            Button(action: onStop) {
                RoundedRectangle(cornerRadius: 2).fill(Theme.contentBackground).frame(width: 9, height: 9)
                    .frame(width: 28, height: 28)
                    .background(Circle().fill(Theme.primaryText))
            }
            .buttonStyle(.plain)
            .help("Stop (esc)")
            .accessibilityIdentifier("chat-stop")
        } else {
            Button(action: onSend) {
                Image(systemName: "arrow.up").font(.system(size: 13, weight: .bold))
                    .foregroundStyle(accentStyle.onColor)
                    .frame(width: 28, height: 28)
                    .background(Circle().fill(hasContent ? accentStyle.color : Theme.pendingGray))
            }
            .buttonStyle(.plain)
            .disabled(!hasContent)
            .help(isWorking ? "Queue message" : "Send")
            .accessibilityIdentifier("chat-send")
        }
    }
}

// MARK: - Time

/// Chat timestamps. One parser for both sources — the ledger writes whole seconds, the
/// transcript milliseconds; a whole-seconds-only parser left every transcript message blank.
/// Messages show their time; the day lives on the divider above them (`DayDivider`), and the
/// full date and time is the time's hover tooltip.
enum ChatTime {
    static func date(_ iso: String) -> Date? { ChatHistory.date(iso) }

    static func short(_ iso: String) -> String { ChatTextCache.label(iso, full: false) }

    static func full(_ iso: String) -> String { ChatTextCache.label(iso, full: true) }
}

/// "Today" / "Yesterday" / "Monday, September 21" — above the first message of each day, so a
/// conversation that spans days says so wherever the reader is.
struct DayDivider: View {
    let ts: String

    var body: some View {
        HStack(spacing: 10) {
            Rectangle().fill(Theme.bubbleBorder).frame(height: 1)
            Text(ChatHistory.dayLabel(ts))
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(Theme.secondaryText)
                .fixedSize()
            Rectangle().fill(Theme.bubbleBorder).frame(height: 1)
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
    }
}

/// The Chat column's width, decided once: 760 pt, or the whole pane when Settings → Appearance asks.
enum ChatColumn {
    static func maxWidth(fullWidth: Bool) -> CGFloat { fullWidth ? .infinity : 760 }
}

private struct ChatColumnWidth: ViewModifier {
    @Environment(\.chatFullWidth) private var fullWidth
    let alignment: Alignment
    func body(content: Content) -> some View {
        content.frame(maxWidth: ChatColumn.maxWidth(fullWidth: fullWidth), alignment: alignment)
    }
}

extension View {
    func chatColumnWidth(alignment: Alignment = .center) -> some View {
        modifier(ChatColumnWidth(alignment: alignment))
    }
}
