import Foundation

/// What a tab's live chat was read from: equal stamps mean the same window, so no read.
/// One field per source; anything else that changes what the live window returns joins here.
struct ChatStamp: Equatable, Sendable {
    var transcript: FileStamp?
    var ledger: FileStamp
    /// The tab's chat anchor (`SessionManager.setChatAnchor`): a new one is a different window.
    var anchor: String?
}

/// A file's path, size and modification time (nil for a file that isn't there).
struct FileStamp: Equatable, Sendable {
    var path: String
    var size: UInt64?
    var modified: Date?

    init(path: String) {
        self.path = path
        let attributes = try? FileManager.default.attributesOfItem(atPath: path)
        size = (attributes?[.size] as? NSNumber)?.uint64Value
        modified = attributes?[.modificationDate] as? Date
    }
}

/// One live-chat read's inputs (`SessionManager.liveChatRead`).
struct LiveChatRead: Sendable {
    var base: URL
    var session: String
    var transcriptPath: String?
    var tools: Bool
    var lineCount: ChatHistory.LineCount?
    var anchor: String?
}
