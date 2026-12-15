import Foundation

/// One row of the Chat list: an item drawn as itself, or a folded run of tool calls and hook
/// notices ("3 tool calls") that opens inline.
public enum ChatRow: Identifiable, Equatable, Sendable {
    case item(ChatItem)
    /// Consecutive activity items (`ChatItem.isActivity`); `id` is the first one's.
    case activity(id: Int, items: [ChatItem])

    public var id: Int {
        switch self {
        case let .item(item): item.id
        case let .activity(id, _): id
        }
    }

    public var ts: String {
        switch self {
        case let .item(item): item.ts
        case let .activity(_, items): items.first?.ts ?? ""
        }
    }
}

/// Settings → Chat's "Show tool calls in the conversation", decided here and nowhere else:
/// on (the default), every item is its own row; off, each run of tool calls and hook notices
/// between messages folds into one row. Anything else — a prompt, a reply, a card, a notice —
/// ends a run, and so does a day divider, which must sit above its row.
public enum ChatRows {
    public static let showToolCallsKey = "admiral.chat.showToolCalls"

    /// A stored value wins; a missing key is on (what Chat always did).
    public static func showToolCalls(in defaults: UserDefaults) -> Bool {
        defaults.object(forKey: showToolCallsKey) as? Bool ?? true
    }

    public static let fullWidthKey = "admiral.chat.fullWidth"

    /// Settings → Chat "Use the full window width": a stored value wins; a missing key is off.
    public static func fullWidth(in defaults: UserDefaults) -> Bool {
        defaults.object(forKey: fullWidthKey) as? Bool ?? false
    }

    public static func build(_ items: [ChatItem], showActivity: Bool, dayBreaks: Set<Int> = [],
                             turnTokens: ChatUsageSettings.TurnTokensMode = .collapsed) -> [ChatRow] {
        let items = turnTokens == .off ? items.filter { if case .usage = $0 { false } else { true } } : items
        guard !showActivity else { return items.map(ChatRow.item) }
        var rows: [ChatRow] = []
        for item in items {
            guard item.isActivity else {
                rows.append(.item(item))
                continue
            }
            if !dayBreaks.contains(item.id), case let .activity(id, run)? = rows.last {
                rows[rows.count - 1] = .activity(id: id, items: run + [item])
            } else {
                rows.append(.activity(id: item.id, items: [item]))
            }
        }
        return rows
    }

    /// The folded row's label: "3 tool calls · 1 hook notice · 1 failed · 1 running".
    public static func summary(_ items: [ChatItem]) -> String {
        var tools = 0, hooks = 0, failed = 0, running = 0
        for item in items {
            switch item {
            case let .tool(_, tool, _):
                tools += 1
                if tool.status == .failed { failed += 1 }
                if tool.status == .running { running += 1 }
            case .hook: hooks += 1
            default: continue
            }
        }
        var parts: [String] = []
        if tools > 0 { parts.append(tools == 1 ? "1 tool call" : "\(tools) tool calls") }
        if hooks > 0 { parts.append(hooks == 1 ? "1 hook notice" : "\(hooks) hook notices") }
        if failed > 0 { parts.append("\(failed) failed") }
        if running > 0 { parts.append("\(running) running") }
        return parts.joined(separator: " · ")
    }
}
