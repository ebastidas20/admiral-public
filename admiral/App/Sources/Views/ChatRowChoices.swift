import SwiftUI
import AdmiralCore

/// The reader's row-local choices in a Chat view — a tool card opened, a diff shown in full, a
/// turn's tokens open, a wide table's sideways offset — kept by the Chat view, by item, instead of
/// in each row's `@State`.
///
/// A row far from the reader is drawn as a spacer (`ChatWindow`), and drawn again when the reader
/// comes back. With its choices in its own state it came back as new — closed, at another height —
/// which also forced the window to move the scroll offset mid-flick. Kept here, it comes back as it
/// was, at the height it had. Each choice is its own small observable, so flipping one redraws
/// that row alone. Rows outside a Chat view (the Activity panel) have no store and keep their own
/// state, as before.
@MainActor final class ChatRowChoices {
    private var choices: [String: RowChoice] = [:]
    /// Bumped as a choice is first made: a reader of a choice not made yet reads this instead, so
    /// that first write still redraws it.
    private let made = MadeCount()
    /// A wide table's sideways offset, by table (not drawn from, so not observed).
    var offsets: [String: CGFloat] = [:]
    /// Heights a row measured inside itself (a tool's output), so it comes back at its full height
    /// on its first frame instead of measuring short, then full, a frame later.
    var heights: [String: CGFloat] = [:]
    /// An open question card's picks and typed text, by item (not drawn from, so not observed).
    var askDrafts: [Int: AskDraft] = [:]

    /// The choice under `key`, or `otherwise` while none was made — a setting it follows until the
    /// reader makes their own. Reading creates nothing.
    func isOn(_ key: String, otherwise: Bool) -> Bool {
        if let choice = choices[key] { return choice.on }
        _ = made.count
        return otherwise
    }

    func set(_ key: String, _ on: Bool) {
        if let choice = choices[key] {
            choice.on = on
        } else {
            choices[key] = RowChoice(on)
            made.count += 1
        }
    }

    /// Another transcript, or the chat was cleared: item ids may be reused.
    func reset() {
        choices = [:]
        offsets = [:]
        heights = [:]
        askDrafts = [:]
        made.count += 1
    }
}

@MainActor @Observable private final class MadeCount {
    var count = 0
}

@MainActor @Observable final class RowChoice {
    var on: Bool
    init(_ on: Bool) { self.on = on }
}

extension EnvironmentValues {
    @Entry var chatRowChoices: ChatRowChoices? = nil
    /// The chat item a view draws, inside a Chat row (`ChatItemView`).
    @Entry var chatItemID: Int? = nil
    /// The Chat view's `openWindow`, inside a row the table hosts (`ChatListView`): a hosting view of
    /// its own may not reach the scene's. Nil elsewhere — the view's own `openWindow` is used.
    @Entry var chatOpenWindow: OpenWindowAction? = nil
}
