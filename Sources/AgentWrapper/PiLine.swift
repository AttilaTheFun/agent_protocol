import AgentProtocol
import Foundation

/// One line of `pi --mode rpc` (JSONL a line on stdio), read as what it means
/// for the conversation: the answer to a command of the wrapper's, an event of
/// the run pi is playing, or a dialog one of pi's own extensions waits on, as
/// pi 1.4.0's docs say each record holds (docs/pi-harness.md). A line it
/// doesn't know means nothing: pi adds events over time, and an unknown one is
/// not a failure.
public enum PiLine: Sendable, Equatable {
    /// The answer to a command, by the id it was sent with: nil for one pi
    /// answered without an id (a line it couldn't parse).
    case reply(Reply)
    case event(Event)
    /// A dialog pi waits on an answer to, by its id: a question one of its own
    /// extensions asked. An unanswered one holds `abort` off, so the wrapper
    /// answers it (PiClient.cancel), or, for the gate's own `confirm` while the
    /// agent asks before acting, asks the driver (PiClient.approval).
    case dialog(Dialog)

    /// An extension's dialog: what it waits on and what it says. `confirm` is
    /// the only method whose answer is a boolean, which is why the gate asks
    /// with it: allow or deny, mapped to `confirmed`.
    public struct Dialog: Sendable, Equatable {
        public var id: String
        public var method: String
        public var title: String?
        public var message: String?

        public init(id: String, method: String, title: String? = nil, message: String? = nil) {
            self.id = id
            self.method = method
            self.title = title
            self.message = message
        }
    }

    public struct Reply: Sendable, Equatable {
        public var id: String?
        public var command: String
        public var success: Bool
        public var error: String?
        /// `get_state`'s: the session the process is in, the model it runs
        /// ("provider/id"), and that model's window. `set_model`'s answer is
        /// the model itself.
        public var sessionID: String?
        public var model: String?
        public var contextWindow: Int?
        /// `get_state`'s: the level it thinks at.
        public var thinkingLevel: String?
        /// `prompt`'s: "started", "queued", or "handled" (the last is one pi
        /// took as a command of its own, so no run began).
        public var disposition: String?
        /// `fork`'s: true when one of pi's own extensions cancelled it, which pi
        /// answers as a success (`rpc-commands.md` §fork).
        public var cancelled: Bool?
    }

    public enum Event: Sendable, Equatable {
        case agentStart
        /// The run settled: nothing more runs for it (`agent_end` is not this
        /// — a retry, a compaction retry or a follow-up can follow).
        case settled(aborted: Bool)
        case textDelta(String)
        case thinking(Bool)
        /// A tool began: its row's name and label, and its arguments as JSON.
        case toolStart(id: String, name: String, label: String, inputJSON: String)
        /// A tool's result, as its row: the call it belongs to, and what it
        /// returned (its words and its pictures).
        case toolEnd(id: String, output: TranscriptDetail.Output)
        /// The assistant's message ended: the tokens its request carried, and
        /// the model. pi ends the user's message too (`json.md` §Event
        /// sequence), which has no usage and is not this.
        case messageEnd(used: Int, model: String?)
        /// What that request spent: its tokens, the cache's share, and what pi
        /// priced it at (`message-types.md` §Usage).
        case spent(AgentProtocol_V1_Usage)
        case compactionStart
        case compactionEnd(before: Int, after: Int?)
        /// The level the model takes, which may be less than the one asked
        /// for (pi clamps it).
        case thinkingLevel(String)
        /// An extension of pi's own failed.
        case extensionError(String)
        /// The run failed, said as it happened (`assistantMessageEvent.error`,
        /// or a retry chain's last).
        case failure(String)
    }

    /// The dialog methods that wait on an answer: the rest of pi's extension
    /// UI are fire-and-forget, and extensions emit them constantly
    /// (`setStatus`, `setWidget`, `notify`).
    static let dialogs: Set<String> = ["confirm", "select", "input", "editor"]

    public static func read(_ line: String) -> [PiLine] {
        guard let object = JSONText.object(line), let type = object["type"] as? String else { return [] }
        switch type {
        case "response":
            return [.reply(reply(object))]
        case "agent_start":
            return [.event(.agentStart)]
        case "agent_settled":
            return [.event(.settled(aborted: object["aborted"] as? Bool ?? false))]
        case "message_update":
            guard let update = object["assistantMessageEvent"] as? [String: Any], let kind = update["type"] as? String
            else { return [] }
            switch kind {
            case "text_delta":
                guard let text = update["delta"] as? String, !text.isEmpty else { return [] }
                return [.event(.textDelta(text))]
            case "thinking_start":
                return [.event(.thinking(true))]
            default:
                // text_start and text_end, thinking_delta and thinking_end,
                // toolcall_*: nothing the session shows (the tools come as
                // tool_execution_*).
                return []
            }
        case "tool_execution_start":
            let name = object["toolName"] as? String ?? "tool"
            let id = object["toolCallId"] as? String ?? name
            let arguments = object["args"]
            return [.event(.toolStart(id: id, name: name, label: label(name: name, arguments: arguments),
                                      inputJSON: JSONText.encode(arguments ?? [String: Any]()) ?? "{}"))]
        case "tool_execution_end":
            guard let id = object["toolCallId"] as? String else { return [] }
            let content = (object["result"] as? [String: Any])?["content"] as? [[String: Any]] ?? []
            let text = content.compactMap { $0["type"] as? String == "text" ? $0["text"] as? String : nil }.joined(separator: "\n")
            let pictures = content.compactMap { part -> TranscriptDetail.Picture? in
                guard part["type"] as? String == "image", let data = part["data"] as? String else { return nil }
                return TranscriptDetail.Picture(base64: data, mediaType: part["mimeType"] as? String)
            }
            return [.event(.toolEnd(id: id, output: TranscriptDetail.Output(id: "result-" + id, toolUseID: id, text: text,
                                                                           isError: object["isError"] as? Bool ?? false,
                                                                           pictures: pictures)))]
        case "message_end":
            let message = object["message"] as? [String: Any] ?? [:]
            // Only the assistant's message carries the request's usage: the
            // user's ends the same way, with none, and a zero there would read
            // as the context emptying on every message sent.
            guard message["role"] as? String == "assistant" else { return [] }
            let usage = message["usage"] as? [String: Any] ?? [:]
            var events: [PiLine] = [.event(.messageEnd(used: usage["totalTokens"] as? Int ?? 0, model: model(message)))]
            if let spent = AccountUsage.piSpent(usage) { events.append(.event(.spent(spent))) }
            return events
        case "compaction_start":
            return [.event(.compactionStart)]
        case "compaction_end":
            let result = object["result"] as? [String: Any] ?? [:]
            return [.event(.compactionEnd(before: result["tokensBefore"] as? Int ?? 0, after: result["estimatedTokensAfter"] as? Int))]
        case "thinking_level_changed":
            guard let level = object["level"] as? String, !level.isEmpty else { return [] }
            return [.event(.thinkingLevel(level))]
        case "extension_error":
            let path = (object["extensionPath"] as? String).map { ($0 as NSString).lastPathComponent }
            let said = object["error"] as? String ?? "an extension failed"
            return [.event(.extensionError(path.map { "\($0): \(said)" } ?? said))]
        case "extension_ui_request":
            guard let method = object["method"] as? String, dialogs.contains(method), let id = object["id"] as? String
            else { return [] }
            return [.dialog(Dialog(id: id, method: method, title: object["title"] as? String,
                                   message: object["message"] as? String))]
        case "agent_end":
            // A provider's refusal after an accepted prompt arrives here and
            // nowhere else: the assistant message that ended the run carries
            // `stopReason: "error"` and the provider's words (pi's json.md:
            // an `error` event becomes message_start/message_end, not a
            // message_update). A retry chain's earlier ends say
            // `willRetry: true` and the last one false; the retry's own end
            // has already told the failure, so only a non-retrying end is read.
            guard object["willRetry"] as? Bool != true else { return [] }
            let ended = object["messages"] as? [[String: Any]] ?? []
            guard let last = ended.last(where: { $0["role"] as? String == "assistant" }),
                  last["stopReason"] as? String == "error" else { return [] }
            return [.event(.failure(last["errorMessage"] as? String ?? "the provider refused the request"))]
        default:
            // turn_start and turn_end, message_start,
            // session_info, model_change, queue_update, entry_appended, …
            return []
        }
    }

    private static func reply(_ object: [String: Any]) -> Reply {
        let data = object["data"] as? [String: Any] ?? [:]
        // `get_state`'s model is its data's; `set_model`'s answer is the model.
        let model = data["model"] as? [String: Any] ?? (data["provider"] != nil ? data : [:])
        let provider = model["provider"] as? String
        let named = model["id"] as? String
        var name: String?
        if let provider, let named {
            name = "\(provider)/\(named)"
        } else if let named {
            name = named
        }
        return Reply(id: object["id"] as? String,
                     command: object["command"] as? String ?? "",
                     success: object["success"] as? Bool ?? false,
                     error: object["error"] as? String,
                     sessionID: data["sessionId"] as? String,
                     model: name,
                     contextWindow: model["contextWindow"] as? Int,
                     thinkingLevel: data["thinkingLevel"] as? String,
                     disposition: data["disposition"] as? String,
                     cancelled: data["cancelled"] as? Bool)
    }

    /// The model a message ran on: the provider and the id together, as the
    /// model list names it.
    private static func model(_ message: [String: Any]) -> String? {
        guard let id = message["model"] as? String, !id.isEmpty else { return nil }
        guard let provider = message["provider"] as? String, !provider.isEmpty else { return id }
        return "\(provider)/\(id)"
    }

    /// A tool call's status line: its name and, where it has one, the command
    /// or file it is about.
    static func label(name: String, arguments: Any?) -> String {
        let summary = summary(arguments)
        return summary.isEmpty ? name : "\(name): \(summary)"
    }

    /// What a call is about, in a line: the field tools name it by first (a
    /// command, a path), else its first string, in the key order JSON gives.
    static func summary(_ arguments: Any?) -> String {
        guard let object = arguments as? [String: Any] else { return "" }
        for key in ["command", "file_path", "path", "pattern", "query", "url"] {
            if let value = object[key] as? String, !value.isEmpty { return firstLine(value) }
        }
        return object.keys.sorted().lazy.compactMap { object[$0] as? String }.first.map(firstLine) ?? ""
    }

    static func firstLine(_ text: String) -> String {
        String((text.split(separator: "\n", omittingEmptySubsequences: false).first ?? "").prefix(200))
    }
}
