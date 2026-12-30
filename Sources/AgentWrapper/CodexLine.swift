import AgentProtocol
import Foundation

/// One line of Codex's app server (`codex app-server`, JSON-RPC a line on
/// stdio), read as what it means for the conversation: an answer to a
/// request of the wrapper's, a request of the server's (an approval, a
/// question), or a notification (an item begun or done, a turn's start and
/// end, the context's tokens). Ported from Visor's CodexOutput, which drove
/// Codex from Visor's server, with its edge cases. A line it doesn't know
/// means nothing.
public enum CodexLine: Sendable, Equatable {
    /// The answer to a request of ours: the thread, turn and model it
    /// names, or what went wrong.
    case reply(id: Int, thread: String?, turn: String?, model: String?, error: String?)
    /// The server asks to run a command or change files: its request's id
    /// (as JSON, to answer under), and what it asks.
    case approval(rpcID: String, Approval)
    /// Codex asks the user (request_user_input): its request's id, and each
    /// question with the id its answer goes back under.
    case questions(rpcID: String, [Question])
    /// The server asks something the wrapper doesn't take (an MCP server's
    /// elicitation, more permissions, a dynamic tool): answered no.
    case asked(rpcID: String, method: String)
    /// A request of the server's is no longer waited on (answered, or the
    /// turn moved on): `serverRequest/resolved`.
    case resolved(rpcID: String)
    /// Words of the agent's message `item` are streaming.
    case text(item: String)
    /// The agent's message, whole, as its item completed.
    case messageCompleted(item: String, text: String)
    /// A command, a file change, an MCP tool or a subagent began: its row's
    /// label, and its input as JSON (what an approval of it shows).
    case toolStarted(id: String, name: String, label: String, inputJSON: String)
    /// A subagent was sent off (running), or ended (not).
    case subagent(id: String, title: String, running: Bool)
    case reasoningStarted
    /// A reasoning item's words, as it completed: its summary (else its
    /// content), the paragraphs joined by blank lines.
    case reasoned(String)
    /// A tool item's result, as it completed: a command's output, an MCP
    /// tool's content (its words and pictures) or error, a picture Codex
    /// looked at (its file).
    case output(TranscriptDetail.Output, files: [String])
    case itemCompleted(id: String, reasoning: Bool)
    /// A turn began: one asked for, or one Codex started itself (working
    /// toward its goal, a review).
    case turnStarted(id: String)
    /// The thread's goal as it stands now (`thread/goal/updated`): its
    /// objective, and active, paused, blocked, usageLimited, budgetLimited
    /// or complete.
    case goal(objective: String, status: String)
    /// The turn ended: with what went wrong, unless it was interrupted.
    case turnCompleted(id: String?, failure: String?, interrupted: Bool)
    /// The last request's tokens (the context), and the model's window.
    case tokens(used: Int, limit: Int?)
    /// The thread's context was compacted (it says no size after).
    case compacted
    /// It began compacting the thread's context.
    case compacting
    /// Something went wrong, said on its own (`error`).
    case failure(String)
    /// How the account is paid for (an `account/read` answer).
    case account(plan: String, subscription: Bool)
    /// The account's windows and credits, whole or in part (an
    /// `account/rateLimits/read` answer, `account/rateLimits/updated`).
    case rateLimits(AccountUsage.CodexLimits)
    /// The thread's running total (`thread/tokenUsage/updated`).
    case spent(AgentProtocol_V1_Usage)

    /// What an approval request asks, as the driver is shown it.
    public struct Approval: Sendable, Equatable {
        /// The server's method, which says how it is answered.
        public var method: String
        /// The item (or legacy call) it is of.
        public var item: String
        /// "Bash" for a command, "Edit" for a file change.
        public var tool: String
        /// What it would do, in a line.
        public var summary: String
        /// What it would do, as JSON: `command` and `cwd`, or `changes`.
        public var inputJSON: String
    }

    /// One of request_user_input's questions.
    public struct Question: Sendable, Equatable {
        public var id: String
        public var question: String
        public var header: String
        public var options: [Option]

        public struct Option: Sendable, Equatable {
            public var label: String
            public var description: String
        }

        /// As Claude Code's AskUserQuestion takes a question, which is how
        /// a driver shows one (Visor's DrivenProcess.prompt).
        var asked: [String: Any] {
            ["question": question, "header": header, "multiSelect": false,
             "options": options.map { ["label": $0.label, "description": $0.description] }]
        }
    }

    /// A line's meaning, with the thread it is of where the line says (a
    /// notification's `threadId`): the session's own, or a subagent's.
    public static func read(_ line: String) -> (thread: String?, lines: [CodexLine]) {
        guard let object = JSONText.object(line) else { return (nil, []) }
        let thread = (object["params"] as? [String: Any])?["threadId"] as? String
        return (thread, parse(object))
    }

    static func parse(_ object: [String: Any]) -> [CodexLine] {
        if let id = object["id"] as? Int, object["method"] == nil {
            let result = object["result"] as? [String: Any]
            var lines: [CodexLine] = [.reply(id: id, thread: (result?["thread"] as? [String: Any])?["id"] as? String,
                                             turn: (result?["turn"] as? [String: Any])?["id"] as? String,
                                             model: result?["model"] as? String,
                                             error: object["error"].map(describe))]
            // The account's reads, told by what they hold.
            if let account = (result?["account"] as? [String: Any]).flatMap(AccountUsage.codexPlan) {
                lines.append(.account(plan: account.plan, subscription: account.subscription))
            }
            if let snapshot = result?["rateLimits"] as? [String: Any] { lines.append(.rateLimits(AccountUsage.CodexLimits(snapshot))) }
            return lines
        }
        guard let method = object["method"] as? String else { return [] }
        let params = object["params"] as? [String: Any] ?? [:]
        // A request of the server's: it has an id (a number or a string).
        if let rawID = object["id"], !(rawID is NSNull), let rpcID = JSONText.encode(rawID) {
            switch method {
            case "item/tool/requestUserInput":
                let asked = params["questions"] as? [[String: Any]] ?? []
                return [.questions(rpcID: rpcID, asked.compactMap(question))]
            case "item/commandExecution/requestApproval":
                let command = params["command"] as? String ?? ""
                var input: [String: Any] = ["command": command]
                if let cwd = params["cwd"] as? String { input["cwd"] = cwd }
                if let reason = params["reason"] as? String { input["reason"] = reason }
                return [.approval(rpcID: rpcID, Approval(method: method, item: params["itemId"] as? String ?? "", tool: "Bash",
                                                         summary: firstLine(command.isEmpty ? params["reason"] as? String ?? "" : command),
                                                         inputJSON: JSONText.encode(input) ?? "{}"))]
            case "item/fileChange/requestApproval":
                // Its changes are its item's (item/started), not here.
                var input: [String: Any] = [:]
                if let reason = params["reason"] as? String { input["reason"] = reason }
                if let root = params["grantRoot"] as? String { input["grantRoot"] = root }
                return [.approval(rpcID: rpcID, Approval(method: method, item: params["itemId"] as? String ?? "", tool: "Edit",
                                                         summary: firstLine(params["reason"] as? String ?? ""),
                                                         inputJSON: JSONText.encode(input) ?? "{}"))]
            case "execCommandApproval":
                // The older protocol's: the command as its words.
                let command = (params["command"] as? [String] ?? []).joined(separator: " ")
                var input: [String: Any] = ["command": command]
                if let cwd = params["cwd"] as? String { input["cwd"] = cwd }
                if let reason = params["reason"] as? String { input["reason"] = reason }
                return [.approval(rpcID: rpcID, Approval(method: method, item: params["callId"] as? String ?? "", tool: "Bash",
                                                         summary: firstLine(command), inputJSON: JSONText.encode(input) ?? "{}"))]
            case "applyPatchApproval":
                let paths = (params["fileChanges"] as? [String: Any] ?? [:]).keys.sorted()
                var input: [String: Any] = ["changes": paths.map { ["path": $0] }]
                if let first = paths.first { input["file_path"] = first }
                if let reason = params["reason"] as? String { input["reason"] = reason }
                return [.approval(rpcID: rpcID, Approval(method: method, item: params["callId"] as? String ?? "", tool: "Edit",
                                                         summary: paths.isEmpty ? "files" : paths.map(lastPart).joined(separator: ", "),
                                                         inputJSON: JSONText.encode(input) ?? "{}"))]
            default:
                return [.asked(rpcID: rpcID, method: method)]
            }
        }
        switch method {
        case "item/agentMessage/delta":
            guard let item = params["itemId"] as? String, params["delta"] is String else { return [] }
            return [.text(item: item)]
        case "item/started":
            guard let item = params["item"] as? [String: Any] else { return [] }
            let id = item["id"] as? String ?? UUID().uuidString
            switch item["type"] as? String {
            case "commandExecution":
                let command = item["command"] as? String ?? "command"
                var input: [String: Any] = ["command": command]
                if let cwd = item["cwd"] as? String { input["cwd"] = cwd }
                return [.toolStarted(id: id, name: "Bash", label: "Bash: \(short(command))", inputJSON: JSONText.encode(input) ?? "{}")]
            case "fileChange":
                let paths = (item["changes"] as? [[String: Any]] ?? []).compactMap { $0["path"] as? String }
                var input: [String: Any] = ["changes": paths.map { ["path": $0] }]
                if let first = paths.first { input["file_path"] = first }
                return [.toolStarted(id: id, name: "Edit", label: "Edit: \(changeSummary(paths))", inputJSON: JSONText.encode(input) ?? "{}")]
            case "mcpToolCall":
                let name = item["tool"] as? String ?? "tool"
                let arguments = JSONText.encode(item["arguments"] ?? [String: Any]()) ?? "{}"
                let summary = short(MCPRelay.summary(item["arguments"] as? [String: Any] ?? [:]))
                // A proxied server's tool through "visor" ("gh__pr_create")
                // by its server and its own name, as Visor shows it.
                if item["server"] as? String == "visor", let shown = shownName(name) {
                    return [.toolStarted(id: id, name: name, label: summary.isEmpty ? shown : shown + " — " + summary, inputJSON: arguments)]
                }
                return [.toolStarted(id: id, name: name, label: "\(name): \(summary)", inputJSON: arguments)]
            case "reasoning":
                return [.reasoningStarted]
            case "imageView":
                let path = item["path"] as? String ?? ""
                return [.toolStarted(id: id, name: "ViewImage", label: "View image: \(lastPart(path))",
                                     inputJSON: JSONText.encode(["path": path]) ?? "{}")]
            case "subAgentActivity":
                let name = (item["agentPath"] as? String).map(subagentName) ?? "a subagent"
                let thread = item["agentThreadId"] as? String ?? id
                switch item["kind"] as? String {
                case "started":
                    // The call that sent it off, as Claude's Agent call is.
                    return [.toolStarted(id: id, name: "Agent", label: "Agent: \(name)", inputJSON: "{}"),
                            .subagent(id: thread, title: name, running: true)]
                case "completed", "interrupted":
                    return [.subagent(id: thread, title: name, running: false)]
                default:
                    return []
                }
            case "contextCompaction":
                return [.compacting]
            case "collabAgentToolCall" where item["tool"] as? String == "wait":
                return [.toolStarted(id: id, name: "Wait", label: "Waiting: its subagents", inputJSON: "{}")]
            default:
                return []
            }
        case "item/completed":
            guard let item = params["item"] as? [String: Any], let id = item["id"] as? String else { return [] }
            let completed = CodexLine.itemCompleted(id: id, reasoning: item["type"] as? String == "reasoning")
            switch item["type"] as? String {
            case "agentMessage":
                guard let text = item["text"] as? String else { return [completed] }
                return [.messageCompleted(item: id, text: text), completed]
            case "contextCompaction":
                return [.compacted, completed]
            case "reasoning":
                let summary = (item["summary"] as? [String] ?? []).joined(separator: "\n\n")
                let words = summary.isEmpty ? (item["content"] as? [String] ?? []).joined(separator: "\n\n") : summary
                return words.isEmpty ? [completed] : [.reasoned(words), completed]
            case "commandExecution":
                let failed = item["status"] as? String == "failed" || item["status"] as? String == "declined"
                    || (item["exitCode"] as? Int).map { $0 != 0 } == true
                let output = TranscriptDetail.Output(id: "result-" + id, toolUseID: id, text: item["aggregatedOutput"] as? String ?? "",
                                                     isError: failed)
                return [.output(output, files: []), completed]
            case "mcpToolCall":
                let content = (item["result"] as? [String: Any])?["content"] as? [[String: Any]] ?? []
                let words = content.compactMap { $0["type"] as? String == "text" ? $0["text"] as? String : nil }.joined(separator: "\n")
                let pictures = content.compactMap { part -> TranscriptDetail.Picture? in
                    guard part["type"] as? String == "image", let data = part["data"] as? String else { return nil }
                    return TranscriptDetail.Picture(base64: data, mediaType: part["mimeType"] as? String)
                }
                let error = (item["error"] as? [String: Any])?["message"] as? String
                let output = TranscriptDetail.Output(id: "result-" + id, toolUseID: id, text: error ?? words,
                                                     isError: error != nil || item["status"] as? String == "failed", pictures: pictures)
                return [.output(output, files: []), completed]
            case "imageView":
                let output = TranscriptDetail.Output(id: "result-" + id, toolUseID: id, text: "", isError: false)
                return [.output(output, files: (item["path"] as? String).map { [$0] } ?? []), completed]
            default:
                return [completed]
            }
        case "turn/started":
            guard let id = (params["turn"] as? [String: Any])?["id"] as? String else { return [] }
            return [.turnStarted(id: id)]
        case "thread/goal/updated":
            guard let goal = params["goal"] as? [String: Any], let objective = goal["objective"] as? String else { return [] }
            return [.goal(objective: objective, status: goal["status"] as? String ?? "active")]
        case "turn/completed":
            let turn = params["turn"] as? [String: Any] ?? [:]
            let interrupted = turn["status"] as? String == "interrupted"
            var failure: String?
            if let error = turn["error"] as? [String: Any], let message = error["message"] as? String, !message.isEmpty, !interrupted {
                failure = message
            } else if turn["status"] as? String == "failed", !interrupted {
                failure = "the turn failed"
            }
            return [.turnCompleted(id: turn["id"] as? String, failure: failure, interrupted: interrupted)]
        case "thread/tokenUsage/updated":
            // The last request's tokens are what the context holds.
            guard let usage = params["tokenUsage"] as? [String: Any] ?? params["usage"] as? [String: Any] else { return [] }
            let used = ((usage["last"] as? [String: Any])?["totalTokens"] as? Int) ?? (usage["totalTokens"] as? Int) ?? 0
            var lines: [CodexLine] = []
            if used > 0 { lines.append(.tokens(used: used, limit: usage["modelContextWindow"] as? Int ?? usage["contextWindow"] as? Int)) }
            // The thread's total: what it has spent (nothing yet, nothing said).
            if let total = usage["total"] as? [String: Any] {
                let spent = AccountUsage.codexSpent(total)
                if spent.input > 0 || spent.output > 0 { lines.append(.spent(spent)) }
            }
            return lines
        case "account/rateLimits/updated":
            guard let snapshot = params["rateLimits"] as? [String: Any] else { return [] }
            return [.rateLimits(AccountUsage.CodexLimits(snapshot))]
        case "thread/compacted":
            return [.compacted]
        case "serverRequest/resolved":
            guard let raw = params["requestId"], !(raw is NSNull), let rpcID = JSONText.encode(raw) else { return [] }
            return [.resolved(rpcID: rpcID)]
        case "error":
            // One Codex retries itself is no failure yet.
            if params["willRetry"] as? Bool == true { return [] }
            guard let message = (params["error"] as? [String: Any])?["message"] as? String ?? params["message"] as? String else { return [] }
            return [.failure(message)]
        default:
            return []
        }
    }

    /// One of request_user_input's questions, by its id.
    static func question(_ item: [String: Any]) -> Question? {
        guard let id = item["id"] as? String, let text = item["question"] as? String else { return nil }
        let options = (item["options"] as? [[String: Any]] ?? []).compactMap { option -> Question.Option? in
            guard let label = option["label"] as? String else { return nil }
            return Question.Option(label: label, description: option["description"] as? String ?? "")
        }
        return Question(id: id, question: text, header: item["header"] as? String ?? "", options: options)
    }

    /// A proxied tool's name as shown, "gh: pr_create" for
    /// "gh__pr_create"; nil for any other.
    static func shownName(_ tool: String) -> String? {
        guard let split = tool.range(of: "__"), split.lowerBound > tool.startIndex else { return nil }
        return tool[..<split.lowerBound] + ": " + tool[split.upperBound...]
    }

    /// A subagent by the last part of its path ("/root/arithmetic").
    static func subagentName(_ path: String) -> String {
        path.split(separator: "/").last.map(String.init) ?? path
    }

    static func short(_ text: String, limit: Int = 80) -> String {
        let line = text.split(separator: "\n").first.map(String.init) ?? text
        return line.count > limit ? String(line.prefix(limit)) + "…" : line
    }

    static func firstLine(_ text: String) -> String {
        String((text.split(separator: "\n", omittingEmptySubsequences: false).first ?? "").prefix(200))
    }

    static func lastPart(_ path: String) -> String {
        path.split(separator: "/").last.map(String.init) ?? path
    }

    static func changeSummary(_ paths: [String]) -> String {
        paths.isEmpty ? "files" : paths.map(lastPart).joined(separator: ", ")
    }

    static func describe(_ error: Any) -> String {
        if let object = error as? [String: Any], let message = object["message"] as? String { return message }
        return "\(error)"
    }
}
