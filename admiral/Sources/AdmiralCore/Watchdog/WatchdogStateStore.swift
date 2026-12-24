import Foundation

/// UserDefaults-backed store of `WatchdogState` keyed by the session's persistent id
/// (its `claudeSessionID`) — the same keying as `SessionAppearanceStore`, so an armed
/// watchdog survives app relaunch and `--resume`, and two tabs in one folder stay
/// independent. The decoded map is kept against the stored bytes it came from: the sidebar asks for
/// every tab's state on every redraw, and each ask decoded the whole map from disk. A read whose
/// bytes are what was decoded answers from memory; bytes another writer changed (a second Admiral on
/// the same profile) are decoded again, and a write merges into them, never over them.
public final class WatchdogStateStore {
    private let defaults: UserDefaults
    private let key = "admiral.watchdogStates.v1"
    private var cache: (data: Data?, map: [String: WatchdogState])?
    /// How many times it decoded the defaults (for tests).
    private(set) var decodes = 0

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    public func state(forSession sessionID: String) -> WatchdogState? {
        load()[sessionID]
    }

    /// `nil` removes the entry (session forgotten).
    public func set(_ state: WatchdogState?, forSession sessionID: String) {
        var map = load()
        map[sessionID] = state
        save(map)
    }

    private func load() -> [String: WatchdogState] {
        let data = defaults.data(forKey: key)
        if let cache, cache.data == data { return cache.map }
        decodes += 1
        let map = data.flatMap { try? JSONDecoder().decode([String: WatchdogState].self, from: $0) } ?? [:]
        cache = (data, map)
        return map
    }

    private func save(_ map: [String: WatchdogState]) {
        guard let data = try? JSONEncoder().encode(map) else { return }
        defaults.set(data, forKey: key)
        cache = (data, map)
    }
}
