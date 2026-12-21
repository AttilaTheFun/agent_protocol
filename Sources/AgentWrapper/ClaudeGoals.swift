// A Claude goal met, as Claude Code's log has it: its stream says nothing
// of a goal, but its session's log (`projects/<key>/<session>.jsonl`) has
// an `attachment` record of type `goal_status`, `met` true once the goal's
// condition holds, with why (`reason`). Read at each turn's end, from where
// it was read last (whole lines only), so each record is seen once; each
// met goal is a row for the driver: role tool, `tool_name` "goal-met", as
// the card Visor makes from the log itself. Only records written since this
// wrapper began (their `timestamp`): a resumed session's log, or a fork's
// copy of it, holds goals met before, which its driver had or never needs
// again (sent again, an old card would land at the end of its thread).

import AgentProtocol
import Foundation

struct ClaudeGoals {
    /// Claude's folder (CLAUDE_CONFIG_DIR, else ~/.claude).
    let folder: URL
    /// The log read so far, and how far.
    private var file: URL?
    private var offset: UInt64 = 0
    /// When this wrapper began: records before it are passed over.
    let since: Date

    init(folder: URL, since: Date = Date()) {
        self.folder = folder
        self.since = since
    }

    /// The goals met since the last look, in the log of `sessionID` (a
    /// harness in `workingDirectory`), as rows. None before the log is
    /// there.
    mutating func met(sessionID: String, workingDirectory: String) -> [AgentProtocol_V1_TranscriptEntry] {
        guard let log = ConversationReturn.files(sessionID: sessionID, workingDirectory: workingDirectory, in: folder).first?.url,
              log.pathExtension == "jsonl" else { return [] }
        if log != file {
            file = log
            offset = 0
        }
        guard let handle = try? FileHandle(forReadingFrom: log) else { return [] }
        defer { try? handle.close() }
        guard (try? handle.seek(toOffset: offset)) != nil, let data = try? handle.readToEnd(), !data.isEmpty,
              let end = data.lastIndex(of: 0x0A) else { return [] }
        let whole = data[data.startIndex...end]
        offset += UInt64(whole.count)
        return whole.split(separator: 0x0A).compactMap { Self.row(Data($0), since: since) }
    }

    /// A log line's met goal, written at `since` or after, as a row; nil for
    /// any other line, and for one with no time it can read.
    static func row(_ line: Data, since: Date) -> AgentProtocol_V1_TranscriptEntry? {
        guard let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any], object["type"] as? String == "attachment",
              let attachment = object["attachment"] as? [String: Any], attachment["type"] as? String == "goal_status",
              attachment["met"] as? Bool == true, let condition = attachment["condition"] as? String,
              let written = (object["timestamp"] as? String).flatMap(Self.date), written >= since else { return nil }
        var row = AgentProtocol_V1_TranscriptEntry()
        row.id = "claude-goal-met-" + ((object["uuid"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? UUID().uuidString.lowercased())
        row.role = .tool
        row.toolName = "goal-met"
        let reason = (attachment["reason"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        row.text = reason.isEmpty ? condition : reason
        return row
    }

    /// A log record's time (ISO 8601, with fractions or not).
    static func date(_ text: String) -> Date? {
        let fractions = ISO8601DateFormatter()
        fractions.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return fractions.date(from: text) ?? ISO8601DateFormatter().date(from: text)
    }
}
