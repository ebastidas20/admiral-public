import Foundation

/// Hold ⌘ alone for `delay` and the sidebar's first nine rows show their ⌘1–⌘9 number; release
/// it, press any key, click, add another modifier or leave the app, and they go. Pure: the app
/// feeds it what AppKit saw and runs the one timer it asks for.
///
/// Each arm gets a new `generation`, and only the timer of the current one shows anything, so a
/// quick tap's timer can never fire into the next hold.
public struct CommandHold: Equatable, Sendable {
    public static let delay: TimeInterval = 0.5

    public enum Event: Equatable, Sendable {
        /// A modifier change; `commandAlone` when ⌘ is the only modifier down (Caps Lock aside).
        case modifiers(commandAlone: Bool)
        case keyDown
        case mouseDown
        /// The app stopped being active (⌘-Tab: the system eats the Tab).
        case deactivated
        /// The timer `startTimer` asked for has run out.
        case elapsed(generation: Int)
    }

    public enum Effect: Equatable, Sendable {
        case none
        /// Call back with `.elapsed(generation:)` after `delay`.
        case startTimer(generation: Int)
    }

    /// Whether the numbers are on screen.
    public private(set) var showing = false
    private var armed = false
    private var generation = 0

    public init() {}

    public mutating func handle(_ event: Event) -> Effect {
        switch event {
        case .modifiers(commandAlone: true):
            guard !armed, !showing else { return .none }
            armed = true
            generation += 1
            return .startTimer(generation: generation)
        case let .elapsed(generation: fired):
            guard armed, fired == generation else { return .none }
            armed = false
            showing = true
            return .none
        case .modifiers(commandAlone: false), .keyDown, .mouseDown, .deactivated:
            armed = false
            showing = false
            generation += 1
            return .none
        }
    }
}
