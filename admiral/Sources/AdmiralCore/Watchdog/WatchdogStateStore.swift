import Foundation

/// UserDefaults-backed store of `WatchdogState` keyed by the session's persistent id
/// (its `claudeSessionID`) — the same keying as `SessionAppearanceStore`, so an armed
/// watchdog survives app relaunch and `--resume`, and two tabs in one folder stay
/// independent. Single-writer: only the app process (WatchdogService) touches it — which is what
/// lets it decode the defaults once and answer from memory after: the sidebar asks for every tab's
/// state on every redraw, and each ask decoded the whole map from disk.
public final class WatchdogStateStore {
    private let defaults: UserDefaults
    private let key = "admiral.watchdogStates.v1"
    private var cache: [String: WatchdogState]?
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
        if let cache { return cache }
        decodes += 1
        let map = defaults.data(forKey: key)
            .flatMap { try? JSONDecoder().decode([String: WatchdogState].self, from: $0) } ?? [:]
        cache = map
        return map
    }

    private func save(_ map: [String: WatchdogState]) {
        cache = map
        guard let data = try? JSONEncoder().encode(map) else { return }
        defaults.set(data, forKey: key)
    }
}
