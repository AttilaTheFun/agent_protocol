import AgentProtocol
import Foundation

/// One line of Claude Code's `--output-format stream-json`, read as what it
/// means for the conversation: its session, its rows, its tools, the end of
/// a turn. A line it doesn't know means nothing. With
/// `--include-partial-messages`, a `stream_event` line says as it happens
/// that a block of the message began (thinking, words, a tool's call),
/// before the whole message comes; the rows still come from the whole
/// messages alone.
public enum ClaudeLine: Sendable, Equatable {
    /// The session began (or resumed): its id and model.
    case started(sessionID: String, model: String)
    /// Words the agent wrote: a row, by the message's id and the block's
    /// place in it.
    case text(id: String, text: String)
    /// The agent thought (its words are its own, not shown): a whole
    /// message's thinking block.
    case thinking
    /// A block of the message under way began (a `stream_event`'s
    /// `content_block_start`), before its message is whole.
    case blockStarted(Block)
    /// The tokens a request of the agent's own carried: its context now.
    case context(used: Int)
    /// A compaction finished: the tokens the context held before, and
    /// after when Claude Code says (`post_tokens`).
    case compacted(before: Int, after: Int?)
    /// A tool call began.
    case toolStarted(id: String, name: String, label: String)
    /// A tool call's result came back.
    case toolFinished(id: String)
    /// The turn ended: whether in error, and why.
    case turnEnded(error: String?)
    /// Claude answered a control request of ours (an interrupt): its id,
    /// and why it failed when it did.
    case controlAnswered(requestID: String, error: String?)

    /// A block of a message under way, as it begins.
    public enum Block: Sendable, Equatable {
        /// The agent began thinking.
        case thinking
        /// The agent began writing words.
        case text
        /// The agent began a tool's call: its id and name (its input, and
        /// so its label, come with the whole message).
        case toolUse(id: String, name: String)
    }

    /// What `line` means, in order; none for a line that isn't JSON or isn't known.
    public static func read(_ line: String) -> [ClaudeLine] {
        guard let data = line.data(using: .utf8),
              let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let type = object["type"] as? String else { return [] }
        switch type {
        case "system":
            // {"type":"system","subtype":"compact_boundary","compact_metadata":{"trigger":…,"pre_tokens":N,"post_tokens"?:M,…}}
            if object["subtype"] as? String == "compact_boundary" {
                let metadata = object["compact_metadata"] as? [String: Any] ?? [:]
                return [.compacted(before: metadata["pre_tokens"] as? Int ?? 0, after: metadata["post_tokens"] as? Int)]
            }
            guard object["subtype"] as? String == "init", let session = object["session_id"] as? String else { return [] }
            return [.started(sessionID: session, model: object["model"] as? String ?? "")]
        case "assistant":
            guard let message = object["message"] as? [String: Any], let content = message["content"] as? [[String: Any]] else { return [] }
            let messageID = message["id"] as? String ?? UUID().uuidString
            // The request's tokens, its cache's included: the context, for
            // the agent's own messages (a subagent's are its own).
            let usage = message["usage"] as? [String: Any] ?? [:]
            let tokens = ["input_tokens", "cache_creation_input_tokens", "cache_read_input_tokens"].reduce(0) { $0 + (usage[$1] as? Int ?? 0) }
            let measured: [ClaudeLine] = tokens > 0 && (object["parent_tool_use_id"] as? String ?? "").isEmpty ? [.context(used: tokens)] : []
            return measured + content.enumerated().compactMap { index, block in
                switch block["type"] as? String {
                case "text":
                    guard let text = block["text"] as? String, !text.isEmpty else { return nil }
                    return .text(id: "\(messageID)-\(index)", text: text)
                case "thinking":
                    return .thinking
                case "tool_use":
                    let name = block["name"] as? String ?? "Tool"
                    return .toolStarted(id: block["id"] as? String ?? "\(messageID)-\(index)", name: name,
                                        label: label(name, block["input"] as? [String: Any] ?? [:]))
                default:
                    return nil
                }
            }
        case "stream_event":
            // {"type":"stream_event","event":{"type":"content_block_start","index":…,"content_block":{"type":…}},
            //  "parent_tool_use_id":…}: a subagent's (a parent tool's id) is its own, not the turn's.
            guard (object["parent_tool_use_id"] as? String ?? "").isEmpty,
                  let event = object["event"] as? [String: Any], event["type"] as? String == "content_block_start",
                  let block = event["content_block"] as? [String: Any] else { return [] }
            switch block["type"] as? String {
            case "thinking", "redacted_thinking":
                return [.blockStarted(.thinking)]
            case "text":
                return [.blockStarted(.text)]
            case "tool_use", "server_tool_use":
                guard let id = block["id"] as? String, !id.isEmpty else { return [] }
                return [.blockStarted(.toolUse(id: id, name: block["name"] as? String ?? "Tool"))]
            default:
                return []
            }
        case "user":
            guard let message = object["message"] as? [String: Any], let content = message["content"] as? [[String: Any]] else { return [] }
            return content.compactMap { block in
                guard block["type"] as? String == "tool_result", let id = block["tool_use_id"] as? String else { return nil }
                return .toolFinished(id: id)
            }
        case "control_response":
            // {"type":"control_response","response":{"subtype":"success"|"error","request_id":…,"error"?:…}}
            guard let response = object["response"] as? [String: Any], let id = response["request_id"] as? String else { return [] }
            let failed = response["subtype"] as? String == "error"
            return [.controlAnswered(requestID: id, error: failed ? (response["error"] as? String ?? "failed") : nil)]
        case "result":
            let failed = object["is_error"] as? Bool ?? false
            return [.turnEnded(error: failed ? (object["result"] as? String ?? object["subtype"] as? String ?? "failed") : nil)]
        default:
            return []
        }
    }

    /// A tool call in a few words: its name, and its command, file or
    /// pattern when it has one.
    static func label(_ name: String, _ input: [String: Any]) -> String {
        for key in ["command", "file_path", "pattern", "url", "description"] {
            if let value = input[key] as? String, !value.isEmpty {
                let short = value.count > 80 ? String(value.prefix(80)) + "…" : value
                return "\(name): \(short)"
            }
        }
        return name
    }

    /// An interrupt of the turn under way, as `--input-format stream-json`
    /// takes it: one line, a control request as Claude Code's SDKs send it
    /// (claude-agent-sdk's `Query.interrupt()`: its `SDKControlRequest` with
    /// an `SDKControlInterruptRequest`). Claude answers it with a
    /// `control_response` of the same `request_id` (`"subtype":"success"`),
    /// then "[Request interrupted by user]" as a user line and the turn's
    /// `result` (`"subtype":"error_during_execution"`), and waits for the
    /// next message (seen of Claude Code 2.1.325).
    public static func interrupt(requestID: String) -> String {
        let request: [String: Any] = ["type": "control_request", "request_id": requestID, "request": ["subtype": "interrupt"]]
        let data = (try? JSONSerialization.data(withJSONObject: request, options: [.sortedKeys])) ?? Data()
        return String(decoding: data, as: UTF8.self)
    }

    /// A user's turn, as `--input-format stream-json` takes it: one line.
    public static func userTurn(_ text: String) -> String {
        let turn: [String: Any] = ["type": "user", "message": ["role": "user", "content": text]]
        let data = (try? JSONSerialization.data(withJSONObject: turn)) ?? Data()
        return String(decoding: data, as: UTF8.self)
    }
}
