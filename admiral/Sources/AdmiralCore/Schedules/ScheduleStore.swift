import Foundation

/// Schedules on disk: `<base>/schedules/<id>.json`, and each one's run index at
/// `<base>/schedules/<id>/runs.jsonl`. Keyed by id, so a rename keeps the history.
///
/// The scheduler asks for `all()` every second and the sidebar for each one's runs every 5 s,
/// so both read through caches shared by every copy of the store: a schedule file is decoded
/// again only when its stamp moved, and a run index is folded from where the last read stopped.
public struct ScheduleStore: Sendable {
    let dir: URL
    private let schedules = StampedFileCache<Schedule> { try? ScheduleStore.decoder.decode(Schedule.self, from: $0) }
    private let runFolds = RunFolds()

    public init(base: URL) {
        dir = base.appendingPathComponent("schedules", isDirectory: true)
    }

    public func all() -> [Schedule] {
        let files = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
        let json = files.filter { $0.pathExtension == "json" }
        schedules.retain(Set(json.map(\.path)))
        return json.compactMap { schedules.value(at: $0) }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    public func save(_ schedule: Schedule) {
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        guard let data = try? Self.encoder(pretty: true).encode(schedule) else { return }
        try? data.write(to: file(schedule.id), options: .atomic)
    }

    /// The schedule and its history.
    public func delete(_ id: UUID) {
        try? FileManager.default.removeItem(at: file(id))
        try? FileManager.default.removeItem(at: runsDir(id))
    }

    /// Append the run's current state; the latest line for a run id is the one that counts.
    public func record(_ run: ScheduleRun, for id: UUID) {
        try? FileManager.default.createDirectory(at: runsDir(id), withIntermediateDirectories: true)
        guard let data = try? Self.encoder(pretty: false).encode(run) else { return }
        AtomicAppend.line(data, to: runsDir(id).appendingPathComponent("runs.jsonl"))
    }

    /// Each run as its latest line, newest first.
    public func runs(for id: UUID) -> [ScheduleRun] {
        runFolds.fold(for: id).read(runsDir(id).appendingPathComponent("runs.jsonl"))
    }

    private func file(_ id: UUID) -> URL { dir.appendingPathComponent("\(id.uuidString).json") }
    private func runsDir(_ id: UUID) -> URL { dir.appendingPathComponent(id.uuidString, isDirectory: true) }

    private static func encoder(pretty: Bool) -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = pretty ? [.prettyPrinted, .sortedKeys] : [.sortedKeys]
        return encoder
    }

    fileprivate static let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }()
}

/// One run index, folded as it grows (`AppendedLines`): the latest line per run id, in
/// first-seen order, re-sorted only after new lines arrive.
private final class RunFold: @unchecked Sendable {
    private let lines = AppendedLines()
    private let lock = NSLock()
    private var latest: [String: ScheduleRun] = [:]
    private var order: [String: Int] = [:]
    private var sorted: [ScheduleRun] = []

    func read(_ url: URL) -> [ScheduleRun] {
        lock.withLock {
            let read = lines.read(url)
            if read.reset { (latest, order, sorted) = ([:], [:], []) }
            guard read.reset || !read.lines.isEmpty else { return sorted }
            for line in read.lines {
                guard let run = try? ScheduleStore.decoder.decode(ScheduleRun.self, from: line) else { continue }
                if order[run.id] == nil { order[run.id] = order.count }
                latest[run.id] = run
            }
            let order = order
            sorted = latest.values.sorted {
                $0.startedAt != $1.startedAt
                    ? $0.startedAt > $1.startedAt
                    : order[$0.id, default: 0] > order[$1.id, default: 0]
            }
            return sorted
        }
    }
}

/// A `RunFold` per schedule id, made on first ask.
private final class RunFolds: @unchecked Sendable {
    private let lock = NSLock()
    private var folds: [UUID: RunFold] = [:]

    func fold(for id: UUID) -> RunFold {
        lock.withLock {
            if let fold = folds[id] { return fold }
            let fold = RunFold()
            folds[id] = fold
            return fold
        }
    }
}
