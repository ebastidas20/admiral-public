import Foundation

/// Passes a stream of "something changed" on at most once per `interval`: the first change after a
/// quiet spell at once, and every change during the spell after it as one, at its end. An
/// immediate request (the reader picked a tab, typed, clicked) goes at once whatever the spell.
///
/// The app model forwards its session manager's changes through one: with many tabs streaming,
/// the manager changes dozens of times a second, and every forwarded change invalidated every view
/// that observes the model — the whole window's SwiftUI root then laid out again, frame after frame,
/// on the main thread the reader's scroll needs.
public final class PublishThrottle {
    public let interval: TimeInterval
    private let now: () -> TimeInterval
    private let schedule: (TimeInterval, @escaping () -> Void) -> Void
    private let send: () -> Void
    private var lastSent: TimeInterval = -.infinity
    private var pending = false

    /// Changes passed on, and changes folded into another (for the scroll probe).
    public private(set) var sent = 0
    public private(set) var folded = 0

    /// `now` is a monotonic clock in seconds; `schedule` runs its block after the delay.
    public init(interval: TimeInterval, now: @escaping () -> TimeInterval,
                schedule: @escaping (TimeInterval, @escaping () -> Void) -> Void, send: @escaping () -> Void) {
        self.interval = interval
        self.now = now
        self.schedule = schedule
        self.send = send
    }

    public func changed(immediate: Bool = false) {
        let t = now()
        if immediate || (!pending && t - lastSent >= interval) {
            fire(at: t)
            return
        }
        folded += 1
        guard !pending else { return }
        pending = true
        schedule(max(0, lastSent + interval - t)) { [weak self] in
            guard let self, self.pending else { return }
            self.fire(at: self.now())
        }
    }

    private func fire(at t: TimeInterval) {
        pending = false   // an immediate send covers what was waiting
        lastSent = t
        sent += 1
        send()
    }
}
