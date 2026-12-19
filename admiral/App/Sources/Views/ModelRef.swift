import SwiftUI

/// The app model, reachable from a view that must not observe it. `@EnvironmentObject` subscribes a
/// view to every change of the model — and through it of every tab — so a view that needs the
/// model only to act (an answer, a menu item) or for values its parent already passes takes this
/// instead. It compares by identity, so injecting it never changes the environment.
struct ModelRef: Equatable {
    weak var model: AppModel?

    static func == (lhs: Self, rhs: Self) -> Bool { lhs.model === rhs.model }
}

extension EnvironmentValues {
    @Entry var modelRef = ModelRef()
}
