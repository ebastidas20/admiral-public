import Foundation

/// Settings → Watchdog → Goals "Goals": whether Admiral asks sessions for goals at all. Off, no
/// prompt carries the goals reminder, no Stop reviews them, and no goals nudge is sent; goals an
/// agent sets anyway still show. Default on.
///
/// A file, not a preference: the `admiral-hook` helper is a separate process that only knows
/// `base`, and the ACP tabs' in-process hooks read the same file, so both obey one switch.
public enum GoalsSwitch {
    /// `<base>/goals/off` — present means off.
    public static func file(base: URL) -> URL {
        base.appendingPathComponent("goals", isDirectory: true).appendingPathComponent("off")
    }

    public static func isOn(base: URL) -> Bool {
        !FileManager.default.fileExists(atPath: file(base: base).path)
    }

    public static func set(_ on: Bool, base: URL) {
        let url = file(base: base)
        if on {
            try? FileManager.default.removeItem(at: url)
        } else {
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                     withIntermediateDirectories: true)
            try? Data().write(to: url)
        }
    }
}
