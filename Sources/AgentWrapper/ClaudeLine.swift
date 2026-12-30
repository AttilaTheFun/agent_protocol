import AgentProtocol
import Foundation

/// One line of Claude Code's `--output-format stream-json`, read as what it
/// means for the conversation: its session, its rows, its tools, the end of
/// a turn. A line it doesn't know means nothing. With
/// `--include-partial-messages`, a `stream_event` line says as it happens
/// that a block of the message began (thinking, words, a tool's call),
/// before the whole message comes; the rows still come from the whole
/// messages alone. A row's detail (its message, the thinking before it, a
/// call's input, a result's words and pictures) is the whole lines' too. A
/// subagent's lines (a parent tool's id) make no rows: its conversation is
/// its own, as Claude Code's file keeps it on a sidechain.
public enum ClaudeLine: Sendable, Equatable {
    /// The session began (or resumed): its id and model.
    case started(sessionID: String, model: String)
    /// The model that wrote a message of the agent's own: another than its
    /// init said when Claude Code fell back in the turn. Never a
    /// subagent's, nor "<synthetic>", the mark on what Claude Code writes
    /// itself.
    case answered(model: String)
    /// Words the agent wrote: a row of the message `message` (the wrapper
    /// numbers its blocks).
    case text(message: String, text: String)
    /// The agent thought: a whole message's thinking block, with its words
    /// (none when redacted). `message` is nil for a subagent's, which is
    /// its own.
    case thinking(message: String?, text: String)
    /// A block of the message under way began (a `stream_event`'s
    /// `content_block_start`), before its message is whole.
    case blockStarted(Block)
    /// The tokens a request of the agent's own carried: its context now.
    case context(used: Int)
    /// A compaction finished: the tokens the context held before, and
    /// after when Claude Code says (`post_tokens`).
    case compacted(before: Int, after: Int?)
    /// It compacts its context from now (true), or no longer does, however
    /// that ended (a `status` line).
    case compacting(Bool)
    /// A tool call began: its row's message (nil for a subagent's call,
    /// which has none) and its input.
    case toolStarted(id: String, name: String, label: String, message: String?, input: TranscriptDetail.Input)
    /// A tool call's result came back.
    case toolFinished(id: String)
    /// What it returned: a row (the agent's own calls' alone).
    case toolResult(TranscriptDetail.Output)
    /// The turn ended: whether in error, and why.
    case turnEnded(error: String?)
    /// How its account is paid for (its init's `apiKeySource`).
    case account(plan: String, subscription: Bool)
    /// Its account's windows (a `rate_limit_event`).
    case limits([AgentProtocol_V1_UsageLimit])
    /// The conversation's running total, as a turn's result says it.
    case spent(AgentProtocol_V1_Usage)
    /// What runs in the background, whole (`background_tasks_changed`).
    case background([AgentProtocol_V1_BackgroundTask])
    /// Claude answered a control request of ours (an interrupt, a model
    /// change, a side question): its id, why it failed when it did, and
    /// what it answered where it answers with words (a side question's).
    case controlAnswered(requestID: String, error: String?, answer: String?)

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
            // {"type":"system","subtype":"background_tasks_changed","tasks":[{"task_id":…,"task_type":…,"description":…}]}
            if object["subtype"] as? String == "background_tasks_changed", let tasks = object["tasks"] as? [[String: Any]] {
                return [.background(tasks.compactMap { task in
                    guard let id = task["task_id"] as? String else { return nil }
                    var running = AgentProtocol_V1_BackgroundTask()
                    running.id = id
                    running.type = task["task_type"] as? String ?? ""
                    running.description_p = task["description"] as? String ?? ""
                    return running
                })]
            }
            if object["subtype"] as? String == "compact_boundary" {
                let metadata = object["compact_metadata"] as? [String: Any] ?? [:]
                return [.compacted(before: metadata["pre_tokens"] as? Int ?? 0, after: metadata["post_tokens"] as? Int)]
            }
            // {"type":"system","subtype":"status","status":"compacting"}, then "status":null with a "compact_result", or
            // "requesting" before a request.
            if object["subtype"] as? String == "status" { return [.compacting(object["status"] as? String == "compacting")] }
            guard object["subtype"] as? String == "init", let session = object["session_id"] as? String else { return [] }
            let account = (object["apiKeySource"] as? String).map { AccountUsage.claudePlan(apiKeySource: $0) }
            return [.started(sessionID: session, model: object["model"] as? String ?? "")]
                + (account.map { [.account(plan: $0.plan, subscription: $0.subscription)] } ?? [])
        case "rate_limit_event":
            guard let info = object["rate_limit_info"] as? [String: Any] else { return [] }
            let limits = AccountUsage.claudeLimits(info)
            return limits.isEmpty ? [] : [.limits(limits)]
        case "assistant":
            guard let message = object["message"] as? [String: Any], let content = message["content"] as? [[String: Any]] else { return [] }
            let messageID = message["id"] as? String ?? UUID().uuidString
            // The request's tokens, its cache's included: the context, for
            // the agent's own messages (a subagent's are its own).
            let usage = message["usage"] as? [String: Any] ?? [:]
            let tokens = ["input_tokens", "cache_creation_input_tokens", "cache_read_input_tokens"].reduce(0) { $0 + (usage[$1] as? Int ?? 0) }
            let own = (object["parent_tool_use_id"] as? String ?? "").isEmpty
            let measured: [ClaudeLine] = tokens > 0 && own ? [.context(used: tokens)] : []
            let model = message["model"] as? String ?? ""
            let answered: [ClaudeLine] = own && !model.isEmpty && !model.hasPrefix("<") ? [.answered(model: model)] : []
            return answered + measured + content.enumerated().compactMap { index, block in
                switch block["type"] as? String {
                case "text":
                    guard own, let text = block["text"] as? String, !text.isEmpty else { return nil }
                    return .text(message: messageID, text: text)
                case "thinking", "redacted_thinking":
                    return .thinking(message: own ? messageID : nil, text: block["thinking"] as? String ?? "")
                case "tool_use":
                    let name = block["name"] as? String ?? "Tool"
                    let input = block["input"] as? [String: Any] ?? [:]
                    return .toolStarted(id: block["id"] as? String ?? "\(messageID)-\(index)", name: name, label: label(name, input),
                                        message: own ? messageID : nil, input: TranscriptDetail.Input(input))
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
            let results = content.filter { $0["type"] as? String == "tool_result" && $0["tool_use_id"] is String }
            let own = (object["parent_tool_use_id"] as? String ?? "").isEmpty
            let uuid = object["uuid"] as? String ?? ""
            return results.flatMap { block -> [ClaudeLine] in
                let id = block["tool_use_id"] as? String ?? ""
                guard own else { return [.toolFinished(id: id)] }
                // Its row by the line's uuid, as Claude Code's file has it,
                // when the line is this result's alone.
                let (text, pictures) = TranscriptDetail.content(block["content"])
                let output = TranscriptDetail.Output(id: results.count == 1 && !uuid.isEmpty ? uuid : "result-" + id, toolUseID: id,
                                                     text: text, isError: block["is_error"] as? Bool ?? false, pictures: pictures)
                return [.toolFinished(id: id), .toolResult(output)]
            }
        case "control_response":
            // {"type":"control_response","response":{"subtype":"success"|"error","request_id":…,"error"?:…}}
            guard let response = object["response"] as? [String: Any], let id = response["request_id"] as? String else { return [] }
            let failed = response["subtype"] as? String == "error"
            let answer = (response["response"] as? [String: Any])?["response"] as? String
            return [.controlAnswered(requestID: id, error: failed ? (response["error"] as? String ?? "failed") : nil, answer: answer)]
        case "result":
            let failed = object["is_error"] as? Bool ?? false
            // Its total told before the turn's end, so the end's state has it.
            return (AccountUsage.claudeSpent(object).map { [.spent($0)] } ?? [])
                + [.turnEnded(error: failed ? (object["result"] as? String ?? object["subtype"] as? String ?? "failed") : nil)]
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

    /// A model change for the turns from now, as Claude Code's SDKs send it
    /// (`setModel`, an `SDKControlSetModelRequest`): a `control_request` of
    /// subtype `set_model`, answered with a `control_response` of the same
    /// `request_id`. No turn begins, and the conversation carries on.
    public static func setModel(requestID: String, model: String) -> String {
        let request: [String: Any] = ["type": "control_request", "request_id": requestID,
                                      "request": ["subtype": "set_model", "model": model]]
        let data = (try? JSONSerialization.data(withJSONObject: request, options: [.sortedKeys])) ?? Data()
        return String(decoding: data, as: UTF8.self)
    }

    /// A question on the side, as Visor's host path asks Claude Code (a
    /// `control_request` of subtype `side_question`, with the questions
    /// asked before it and their answers as `history`): answered with a
    /// `control_response` whose `response.response` is the answer. The
    /// conversation isn't touched.
    public static func sideQuestion(requestID: String, question: String, earlier: [(question: String, answer: String)]) -> String {
        let history = earlier.map { ["question": $0.question, "response": $0.answer] }
        let request: [String: Any] = ["type": "control_request", "request_id": requestID,
                                      "request": ["subtype": "side_question", "question": question, "history": history]]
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
