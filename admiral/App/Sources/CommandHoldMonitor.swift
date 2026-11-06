import AppKit
import AdmiralCore

/// The AppKit side of `CommandHold`: hold ⌘ alone ~0.5 s and `onChange(true)`; any other input
/// and `onChange(false)`. It only watches. Every event is handed back untouched, so ⌘1–⌘9 and
/// every other menu shortcut still reach the menu (local monitors run before key equivalents).
@MainActor
final class CommandHoldMonitor {
    private var state = CommandHold()
    private var monitor: Any?
    private var held: NSEvent.ModifierFlags = []
    private let onChange: (Bool) -> Void

    init(onChange: @escaping (Bool) -> Void) { self.onChange = onChange }

    func start() {
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(
            matching: [.flagsChanged, .keyDown, .leftMouseDown, .rightMouseDown]
        ) { [weak self] event in
            MainActor.assumeIsolated { self?.observe(event) }
            return event
        }
        // ⌘-Tab: the system takes the Tab, so all the app sees is that it is no longer active.
        NotificationCenter.default.addObserver(
            forName: NSApplication.didResignActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.held = []
                self?.handle(.deactivated)
            }
        }
    }

    /// The modifiers that decide "⌘ alone". Caps Lock is not one of them.
    nonisolated static let tracked: NSEvent.ModifierFlags = [.command, .shift, .option, .control, .function]

    /// What `CommandHold` makes of an AppKit event, or nil when it is none of its business.
    /// `previousHeld` is the tracked modifiers before this event: `commandAlone: true` only
    /// means a real ⌘-down transition (⌘ newly pressed, nothing else down). A flagsChanged that
    /// leaves the tracked modifiers as they were (Caps Lock toggled, a repeat) is nil.
    nonisolated static func event(
        for event: NSEvent,
        previousHeld: NSEvent.ModifierFlags = []
    ) -> CommandHold.Event? {
        switch event.type {
        case .flagsChanged:
            let now = event.modifierFlags.intersection(tracked)
            guard now != previousHeld else { return nil }
            return .modifiers(commandAlone: now == .command && !previousHeld.contains(.command))
        case .keyDown:
            return .keyDown
        default:
            return .mouseDown
        }
    }

    private func observe(_ nsEvent: NSEvent) {
        let previous = held
        if nsEvent.type == .flagsChanged { held = nsEvent.modifierFlags.intersection(Self.tracked) }
        if let event = Self.event(for: nsEvent, previousHeld: previous) { handle(event) }
    }

    private func handle(_ event: CommandHold.Event) {
        let was = state.showing
        if case let .startTimer(generation) = state.handle(event) {
            DispatchQueue.main.asyncAfter(deadline: .now() + CommandHold.delay) { [weak self] in
                MainActor.assumeIsolated { self?.handle(.elapsed(generation: generation)) }
            }
        }
        if state.showing != was { onChange(state.showing) }
    }
}
