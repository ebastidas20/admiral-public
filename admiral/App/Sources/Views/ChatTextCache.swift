import Foundation
import AdmiralCore

/// What a chat row derives from its text that never changes once shown — its styled text (markdown,
/// and links checked against the disk), its markdown blocks, its time labels — kept across draws.
/// A row drawn again (scrolled back to, a page paged in again) took all of it from scratch.
/// Bounded caches — by count and by the text they hold (a cost of its UTF-8 bytes, so a few huge
/// messages can't pin memory); a miss just recomputes.
enum ChatTextCache {
    private final class Box<Value>: NSObject {
        let value: Value
        let made = ProcessInfo.processInfo.systemUptime
        init(_ value: Value) { self.value = value }
    }

    /// How long a styled text is kept: its links were checked against the disk when it was made, and a
    /// file created since (an agent writes the path it just named) should become a link.
    static let styledLifetime: TimeInterval = 60

    nonisolated(unsafe) private static let styled: NSCache<NSString, Box<AttributedString>> = {
        let cache = NSCache<NSString, Box<AttributedString>>()
        cache.countLimit = 3000
        cache.totalCostLimit = 16 << 20
        return cache
    }()
    nonisolated(unsafe) private static let markdown: NSCache<NSString, Box<[ChatBlock]>> = {
        let cache = NSCache<NSString, Box<[ChatBlock]>>()
        cache.countLimit = 3000
        cache.totalCostLimit = 16 << 20
        return cache
    }()
    nonisolated(unsafe) private static let labels: NSCache<NSString, NSString> = {
        let cache = NSCache<NSString, NSString>()
        cache.countLimit = 6000
        return cache
    }()

    static func attributed(_ key: String) -> AttributedString? {
        guard let kept = styled.object(forKey: key as NSString) else { return nil }
        guard ProcessInfo.processInfo.systemUptime - kept.made < styledLifetime else {
            styled.removeObject(forKey: key as NSString)
            return nil
        }
        return kept.value
    }

    static func keep(_ value: AttributedString, for key: String) {
        styled.setObject(Box(value), forKey: key as NSString, cost: key.utf8.count)
    }

    static func blocks(_ text: String) -> [ChatBlock] {
        if let kept = markdown.object(forKey: text as NSString) { return kept.value }
        let blocks = ChatMarkdown.blocks(text)
        markdown.setObject(Box(blocks), forKey: text as NSString, cost: text.utf8.count)
        return blocks
    }

    /// A message's time ("2:05 PM") or its full date and time (the hover).
    static func label(_ iso: String, full: Bool) -> String {
        let key = (full ? "f|" : "s|") + iso
        if let kept = labels.object(forKey: key as NSString) { return kept as String }
        let label = full ? ChatHistory.fullLabel(iso) : ChatHistory.timeLabel(iso)
        labels.setObject(label as NSString, forKey: key as NSString)
        return label
    }
}
