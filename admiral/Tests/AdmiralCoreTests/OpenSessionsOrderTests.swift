import XCTest
@testable import AdmiralCore

/// The saved tab order is the user's: re-saving a record (rename, team, an ACP tab's handshake)
/// must not move it to the end.
final class OpenSessionsOrderTests: XCTestCase {
    private func store() -> OpenSessionsStore {
        let suite = "open-order-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        return OpenSessionsStore(defaults: defaults)
    }

    private func record(_ id: String) -> OpenSessionRecord {
        OpenSessionRecord(cwd: "/tmp", sessionID: id, callsign: id)
    }

    func testUpsertingAnExistingRecordKeepsItsPlace() {
        let s = store()
        for id in ["a", "b", "c"] { s.upsert(record(id)) }
        var renamed = record("a")
        renamed.callsign = "renamed"
        s.upsert(renamed)
        XCTAssertEqual(s.all().map(\.sessionID), ["a", "b", "c"])
        XCTAssertEqual(s.all().first?.callsign, "renamed")
    }

    func testANewRecordIsAppended() {
        let s = store()
        for id in ["a", "b"] { s.upsert(record(id)) }
        s.upsert(record("c"))
        XCTAssertEqual(s.all().map(\.sessionID), ["a", "b", "c"])
    }

    func testAReorderSurvivesALaterUpsert() {
        let s = store()
        for id in ["a", "b", "c"] { s.upsert(record(id)) }
        s.reorder(["c", "a", "b"])
        s.upsert(record("c"))   // e.g. an ACP tab re-saved after its handshake
        XCTAssertEqual(s.all().map(\.sessionID), ["c", "a", "b"])
    }

    func testSettingARestoreCommandKeepsThePlace() {
        let s = store()
        for id in ["a", "b", "c"] { s.upsert(record(id)) }
        s.setRestoreCommand(sessionID: "a", command: "k9s")
        XCTAssertEqual(s.all().map(\.sessionID), ["a", "b", "c"])
        XCTAssertEqual(s.all().first?.restoreCommand, "k9s")
    }
}
