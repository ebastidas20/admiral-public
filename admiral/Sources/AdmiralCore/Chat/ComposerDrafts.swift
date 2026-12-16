import Foundation

/// What a tab's Chat composer holds before it is sent.
public struct ComposerDraft: Equatable, Sendable {
    public var text: String
    public var attachments: [String]

    public init(text: String = "", attachments: [String] = []) {
        self.text = text
        self.attachments = attachments
    }

    public var isEmpty: Bool { text.isEmpty && attachments.isEmpty }
}

/// One unsent draft per tab, so switching tabs never loses a half-typed message. The Chat view
/// is rebuilt per tab (`.id(session.id)`, for fresh paging), so the draft cannot live in it.
/// Deliberately not observable: a keystroke must not re-render the app. In memory only.
@MainActor
public final class ComposerDrafts {
    private var drafts: [UUID: ComposerDraft] = [:]

    public init() {}

    var count: Int { drafts.count }

    public func draft(for tab: UUID) -> ComposerDraft { drafts[tab] ?? ComposerDraft() }

    public func set(_ draft: ComposerDraft, for tab: UUID) {
        drafts[tab] = draft.isEmpty ? nil : draft
    }

    /// Drops the drafts of tabs that are gone.
    public func retain(only tabs: Set<UUID>) {
        drafts = drafts.filter { tabs.contains($0.key) }
    }
}
