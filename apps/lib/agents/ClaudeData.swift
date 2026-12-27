import Foundation

// Claude's top-level transcripts share the app's session model, but retain their own
// IDs, storage, tool payloads, and resume command. Never move them into Codex storage.
enum ClaudeData {
    static var home: URL {
        if let value = ProcessInfo.processInfo.environment["CLAUDE_CONFIG_DIR"], !value.isEmpty {
            return URL(fileURLWithPath: value, isDirectory: true)
        }
        return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude")
    }

    /// Where the Claude desktop app writes which sessions are archived, as `claude-sessions` reads it.
    static var desktopSessions: URL {
        let value = ProcessInfo.processInfo.environment["CLAUDE_DESKTOP_HOME"] ?? ""
        let home = value.isEmpty ? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/Claude")
            : URL(fileURLWithPath: value, isDirectory: true)
        return home.appendingPathComponent("claude-code-sessions")
    }

    static func date(_ value: Any?) -> Date? {
        if let number = value as? NSNumber {
            let seconds = number.doubleValue
            return Date(timeIntervalSince1970: seconds > 1e11 ? seconds / 1_000 : seconds)
        }
        return CodexData.parseDate(value)
    }

    // Return only committed JSONL records. Appending half a line never consumes it.
    @discardableResult
    static func readRecords(_ path: URL, from offset: UInt64, consume: ([String: Any], UInt64) -> Void) -> (offset: UInt64, reset: Bool, hasMore: Bool) {
        guard let handle = try? FileHandle(forReadingFrom: path) else { return (offset, false, false) }
        defer { try? handle.close() }
        let size = (try? handle.seekToEnd()) ?? 0
        let start = offset <= size ? offset : 0
        try? handle.seek(toOffset: start)
        guard let data = try? CodexData.readChunk(handle) else { return (start, start != offset, false) }
        let length = CodexData.eachRecord(data, isWanted: { !isOtherRecord($0, $1) }) { consume($0, start + UInt64($1)) }
        return (start + UInt64(length), start != offset, length > 0 && start + UInt64(data.count) < size)
    }

    // Request logs and snapshots, up to a third of a transcript, start with their type. Messages start with
    // their parent's ID, so a record that starts with a type the conversation doesn't show needs no parsing.
    private static let typeStart = Array(#"{"type":""#.utf8)
    private static let shownTypes = ["user", "assistant", "system", "attachment"].map { Array(($0 + "\"").utf8) }

    private static func isOtherRecord(_ data: Data, _ line: Range<Int>) -> Bool {
        data.withUnsafeBytes { bytes in
            func has(_ text: [UInt8], at start: Int) -> Bool {
                start + text.count <= line.upperBound && memcmp(bytes.baseAddress! + start, text, text.count) == 0
            }
            return has(typeStart, at: line.lowerBound) && !shownTypes.contains { has($0, at: line.lowerBound + typeStart.count) }
        }
    }

    static func blocks(_ record: [String: Any]) -> [[String: Any]] {
        guard let message = record["message"] as? [String: Any] else { return [] }
        if let text = message["content"] as? String { return [["type": "text", "text": text]] }
        return message["content"] as? [[String: Any]] ?? []
    }

    static func visibleText(_ record: [String: Any]) -> String {
        guard record["isMeta"] as? Bool != true, record["isSidechain"] as? Bool != true else { return "" }
        return blocks(record).compactMap { block -> String? in
            switch block["type"] as? String {
            case "text": return block["text"] as? String
            case "image": return "[Image attachment]"
            case "document": return "[Document attachment]"
            default: return nil
            }
        }.joined(separator: "\n\n")
    }

    static func deliveredQueuedText(_ record: [String: Any]) -> String? {
        guard record["type"] as? String == "attachment", record["isMeta"] as? Bool != true,
              let attachment = record["attachment"] as? [String: Any],
              attachment["type"] as? String == "queued_command",
              (attachment["origin"] as? [String: Any])?["kind"] as? String == "human" || attachment["humanTurn"] as? Bool == true,
              let text = attachment["prompt"] as? String, !text.isEmpty else { return nil }
        return text
    }

    static func readTranscript(_ path: URL, from offset: UInt64 = 0, activity: inout TimelineBuilder) -> TranscriptChunk {
        // URL resource values may be cached across appends; read a fresh size.
        let size = ((try? FileManager.default.attributesOfItem(atPath: path.path)[.size]) as? NSNumber)?.uint64Value ?? 0
        let reset = offset > size
        if offset == 0 || reset { activity = TimelineBuilder() }
        var messages: [TranscriptMessage] = []
        let result = readRecords(path, from: reset ? 0 : offset) { record, position in
            messages += activity.consumeClaude(record, path: path, offset: position)
        }
        return TranscriptChunk(messages: messages, nextOffset: result.offset, didReset: reset, hasMore: result.hasMore)
    }

}
