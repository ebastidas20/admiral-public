import Foundation

/// Settings → Appearance "Use the full window width": the Chat column spans the pane instead of
/// the 760 pt reading column.
public enum ChatFullWidth {
    public static let key = "admiral.chat.fullWidth"

    /// A stored value wins; a missing key is off.
    public static func stored(in defaults: UserDefaults) -> Bool {
        defaults.object(forKey: key) as? Bool ?? false
    }
}
