import XCTest
@testable import AdmiralCore

@MainActor
final class ComposerDraftsTests: XCTestCase {
    func testEachTabKeepsItsOwnDraft() {
        let drafts = ComposerDrafts()
        let a = UUID(), b = UUID()
        drafts.set(ComposerDraft(text: "half a thought", attachments: ["/tmp/x"]), for: a)
        drafts.set(ComposerDraft(text: "other"), for: b)
        XCTAssertEqual(drafts.draft(for: a), ComposerDraft(text: "half a thought", attachments: ["/tmp/x"]))
        XCTAssertEqual(drafts.draft(for: b).text, "other")
        XCTAssertTrue(drafts.draft(for: UUID()).isEmpty)
    }

    func testAnEmptyDraftIsForgotten() {
        let drafts = ComposerDrafts()
        let a = UUID()
        drafts.set(ComposerDraft(text: "x"), for: a)
        drafts.set(ComposerDraft(), for: a)   // sent, or erased
        XCTAssertEqual(drafts.count, 0)
    }

    func testAClosedTabsDraftIsDropped() {
        let drafts = ComposerDrafts()
        let kept = UUID(), closed = UUID()
        drafts.set(ComposerDraft(text: "keep"), for: kept)
        drafts.set(ComposerDraft(text: "gone"), for: closed)
        drafts.retain(only: [kept])
        XCTAssertEqual(drafts.draft(for: kept).text, "keep")
        XCTAssertTrue(drafts.draft(for: closed).isEmpty)
    }
}
