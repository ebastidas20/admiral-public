import XCTest
@testable import AdmiralCore

/// The tick's file reads: decoded once per change, appended logs read from where they stopped.
final class FileCachesTests: XCTestCase {
    private var dir: URL!

    override func setUp() {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("file-caches-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }
    override func tearDown() { try? FileManager.default.removeItem(at: dir) }

    private func write(_ text: String, to url: URL, atomic: Bool = true) {
        try? Data(text.utf8).write(to: url, options: atomic ? .atomic : [])
    }

    private func append(_ text: String, to url: URL) {
        guard let handle = try? FileHandle(forWritingTo: url) else { return write(text, to: url, atomic: false) }
        handle.seekToEndOfFile()
        handle.write(Data(text.utf8))
        try? handle.close()
    }

    // MARK: - StampedFileCache

    func testDecodesOncePerChange() {
        var decodes = 0
        let cache = StampedFileCache<String> { decodes += 1; return String(data: $0, encoding: .utf8) }
        let url = dir.appendingPathComponent("a.json")
        XCTAssertNil(cache.value(at: url), "missing")
        XCTAssertEqual(decodes, 0)
        write("one", to: url)
        XCTAssertEqual(cache.value(at: url), "one", "appeared")
        for _ in 0..<10 { _ = cache.value(at: url) }
        XCTAssertEqual(decodes, 1, "unchanged: no read, no decode")
        // Same size, written atomically (a new inode): still seen.
        write("two", to: url)
        XCTAssertEqual(cache.value(at: url), "two")
        // Same size in place, a moment later: the mtime moves.
        Thread.sleep(forTimeInterval: 0.01)
        write("six", to: url, atomic: false)
        XCTAssertEqual(cache.value(at: url), "six")
        try? FileManager.default.removeItem(at: url)
        XCTAssertNil(cache.value(at: url), "removed")
        XCTAssertEqual(decodes, 3)
    }

    func testStructuredOutputStateSeesAHookHelpersWrite() {
        let cache = StampedFileCache<StructuredOutputSlots>(decode: StructuredOutputStore.decode)
        let url = AdmiralPaths.structuredOutputFile(base: dir, token: "t")
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        XCTAssertNil(cache.value(at: url)?[.watchdog])
        let state = StructuredOutputState(schema: .object([:]), delivery: .toolUse)
        StructuredOutputStore.write(state, base: dir, token: "t", type: .watchdog)
        XCTAssertEqual(cache.value(at: url)?[.watchdog]?.blocks, 0)
        var blocked = state
        blocked.blocks = 1
        StructuredOutputStore.write(blocked, base: dir, token: "t", type: .watchdog)
        XCTAssertEqual(cache.value(at: url)?[.watchdog]?.blocks, 1)
        StructuredOutputStore.clearAll(base: dir, token: "t")
        XCTAssertNil(cache.value(at: url))
    }

    func testGoalsStoreSeesEveryWriter() throws {
        let store = GoalsStore(base: dir)
        let other = GoalsStore(base: dir)   // the bridge's, or the hook helper's
        guard case let .success(goals) = SessionGoals.make(from: ["ship it"]) else { return XCTFail() }
        XCTAssertNil(store.goals(forSession: "s"))
        other.set(goals, forSession: "s")
        XCTAssertEqual(store.goals(forSession: "s")?.outstanding.count, 1)
        other.update(forSession: "s") { _ = $0.apply(statuses: [$0.visible[0].id: .met]) }
        XCTAssertEqual(store.goals(forSession: "s")?.outstanding.count, 0)
        other.set(nil, forSession: "s")
        XCTAssertNil(store.goals(forSession: "s"))
    }

    func testSessionFilesAreDecodedOncePerChangeAndForgottenWhenGone() throws {
        let home = dir.appendingPathComponent("home")
        let sessions = home.appendingPathComponent("sessions")
        try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)
        var decodes = 0
        let cache = StampedFileCache<ClaudeSessionFile> {
            decodes += 1
            return try? JSONDecoder().decode(ClaudeSessionFile.self, from: $0)
        }
        write(#"{"pid":1,"sessionId":"a","status":"busy","updatedAt":1}"#, to: sessions.appendingPathComponent("1.json"))
        write(#"{"pid":2,"sessionId":"b","status":"idle","updatedAt":1}"#, to: sessions.appendingPathComponent("2.json"))
        XCTAssertEqual(ClaudeSessionFile.all(claudeHomes: [home], cache: cache).count, 2)
        _ = ClaudeSessionFile.all(claudeHomes: [home], cache: cache)
        XCTAssertEqual(decodes, 2)
        write(#"{"pid":1,"sessionId":"a","status":"idle","updatedAt":2}"#, to: sessions.appendingPathComponent("1.json"))
        try FileManager.default.removeItem(at: sessions.appendingPathComponent("2.json"))
        let files = ClaudeSessionFile.all(claudeHomes: [home], cache: cache)
        XCTAssertEqual(files.map(\.status), ["idle"])
        XCTAssertEqual(decodes, 3)
    }

    // MARK: - AppendedLines

    func testAppendedLinesReadsOnlyWhatWasAppended() {
        let url = dir.appendingPathComponent("log.jsonl")
        let lines = AppendedLines()
        XCTAssertEqual(lines.read(url).lines, [])
        write("a\nb\n", to: url, atomic: false)
        XCTAssertEqual(lines.read(url).lines.map { String(decoding: $0, as: UTF8.self) }, ["a", "b"])
        XCTAssertEqual(lines.read(url).lines, [], "nothing new")
        append("c\npart", to: url)
        XCTAssertEqual(lines.read(url).lines.map { String(decoding: $0, as: UTF8.self) }, ["c"],
                       "a line still being written waits")
        append("ial\n", to: url)
        let read = lines.read(url)
        XCTAssertFalse(read.reset)
        XCTAssertEqual(read.lines.map { String(decoding: $0, as: UTF8.self) }, ["partial"])
    }

    func testAppendedLinesStartsOverOnShrinkReplaceAndRemove() {
        let url = dir.appendingPathComponent("log.jsonl")
        let lines = AppendedLines()
        write("aaaa\nbbbb\n", to: url, atomic: false)
        _ = lines.read(url)
        write("x\n", to: url, atomic: false)   // shrank (truncated in place)
        var read = lines.read(url)
        XCTAssertTrue(read.reset)
        XCTAssertEqual(read.lines.map { String(decoding: $0, as: UTF8.self) }, ["x"])
        write("y\nz\nlonger\n", to: url)        // replaced by a bigger file (another inode)
        read = lines.read(url)
        XCTAssertTrue(read.reset)
        XCTAssertEqual(read.lines.count, 3)
        try? FileManager.default.removeItem(at: url)
        XCTAssertTrue(lines.read(url).reset)
        XCTAssertFalse(lines.read(url).reset, "said once")
    }

    // MARK: - Touched repos, incrementally

    private func event(_ root: String?, branch: String?) -> String {
        let e = TouchedRepoEvent(ts: "t", tool: "Edit", filePath: "\(root ?? "/x")/f", repoRoot: root,
                                 branch: branch, insideSessionRoot: true)
        return String(decoding: try! JSONEncoder().encode(e), as: UTF8.self) + "\n"
    }

    func testTouchedReposFoldMatchesAFullReadAcrossAppendsAndAShrink() {
        let url = dir.appendingPathComponent("touched.jsonl")
        let fold = TouchedReposFold()
        XCTAssertEqual(fold.read(url), [], "first read answers, even with no log")
        XCTAssertNil(fold.read(url), "then nil until something changes")
        append(event("/r1", branch: "main") + event(nil, branch: nil), to: url)
        XCTAssertEqual(fold.read(url), TouchedReposReader.read(logURL: url))
        append(event("/r1", branch: "feature") + event("/r2", branch: "main"), to: url)
        let grown = fold.read(url)
        XCTAssertEqual(grown, TouchedReposReader.read(logURL: url))
        XCTAssertEqual(grown?.first?.branches, ["main", "feature"])
        XCTAssertEqual(grown?.first?.filesWritten, 2)
        XCTAssertNil(fold.read(url))
        write(event("/r3", branch: "dev"), to: url)   // a new log (a relaunch's)
        XCTAssertEqual(fold.read(url)?.map(\.root), ["/r3"])
    }

    // MARK: - Schedules

    func testScheduleRunsFoldAppendsAndStartsOverAfterDelete() {
        let store = ScheduleStore(base: dir)
        let id = UUID()
        XCTAssertEqual(store.runs(for: id), [])
        var run = ScheduleRun(trigger: .cron, status: .running, scheduledFor: nil, startedAt: Date())
        store.record(run, for: id)
        XCTAssertEqual(store.runs(for: id).map(\.status), [.running])
        run.status = .succeeded
        store.record(run, for: id)
        let later = ScheduleRun(trigger: .now, status: .failed, scheduledFor: nil, startedAt: Date().addingTimeInterval(5))
        store.record(later, for: id)
        XCTAssertEqual(store.runs(for: id).map(\.status), [.failed, .succeeded], "newest first, latest line per run")
        store.delete(id)
        XCTAssertEqual(store.runs(for: id), [])
        store.record(run, for: id)
        XCTAssertEqual(store.runs(for: id).map(\.id), [run.id])
    }

    func testScheduleListSeesAnEditAndADelete() {
        let store = ScheduleStore(base: dir)
        var schedule = Schedule(name: "b", cron: "0 9 * * *", cwd: "/tmp", prompt: "p", lastFire: Date())
        store.save(schedule)
        store.save(Schedule(name: "a", cron: "0 9 * * *", cwd: "/tmp", prompt: "p", lastFire: Date()))
        XCTAssertEqual(store.all().map(\.name), ["a", "b"])
        schedule.prompt = "edited"
        store.save(schedule)
        XCTAssertEqual(store.all().first { $0.id == schedule.id }?.prompt, "edited")
        store.delete(schedule.id)
        XCTAssertEqual(store.all().map(\.name), ["a"])
    }

    func testCadence() {
        var cadence = Cadence(every: 30)
        let t0 = Date()
        XCTAssertTrue(cadence.due(t0))
        XCTAssertFalse(cadence.due(t0.addingTimeInterval(29)))
        XCTAssertTrue(cadence.due(t0.addingTimeInterval(30)))
        XCTAssertFalse(cadence.due(t0.addingTimeInterval(31)))
    }
}
