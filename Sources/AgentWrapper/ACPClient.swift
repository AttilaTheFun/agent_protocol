import AgentProtocol
import Foundation

/// The wrapper's side of the Agent Client Protocol (version 1,
/// agentclientprotocol.com), as Antigravity's `agy acp` speaks it:
/// `initialize`, then a session made (or resumed by id) at once; each
/// message a `session/prompt` on it, which is answered when the turn ends;
/// `session/cancel` to stop one. The words come in pieces
/// (`session/update`), put together here into rows; what the agent asks to
/// do (`session/request_permission`) is an approval for the driver, or is
/// allowed when the agent acts without asking.
///
/// The files and the terminal stay the harness's own: neither is offered
/// to it, so it works as it does in its own terminal.
struct ACPClient: HarnessClient {
    struct Settings: Sendable, Equatable {
        var folder: String
        /// Whether the driver is asked before the agent acts.
        var asks: Bool
        var model: String
        var effort: String
        /// The session's MCP servers (`mcpServers`), as JSON.
        var servers: String = "[]"
        /// The servers left out of them, by name: they need a token.
        var leftOut: [String] = []
    }

    private enum Request: Sendable {
        case initialize
        case session(resuming: Bool)
        case prompt
        case option(String, model: String)
    }

    let name: String
    private(set) var settings: Settings
    private(set) var sessionID: String?
    private var nextID = 1
    private var requests: [Int: Request] = [:]
    /// The words of a turn asked for before the session was there.
    private var held: String?
    /// Whether a prompt is under way, and stopped before the session was
    /// there to stop it in.
    private var prompting = false
    /// Why there is no session, once it was refused.
    private var refused: String?
    /// The options for the model and its effort: their ids and values.
    private var options: [String: (id: String, values: [String])] = [:]
    /// The model the session last said it is on.
    private var model = ""
    /// The message and the thoughts coming in pieces.
    private var message: (id: String, text: String)?
    private var thought = ""
    /// The tool calls under way: what each was last said to be.
    private var calls: [String: Call] = [:]
    /// The permissions asked: each one's options, by the request's id.
    private var asked: [String: [(id: String, kind: String)]] = [:]

    private struct Call: Sendable {
        var name = ""
        var title = ""
        var input = "{}"
        var text = ""
    }

    init(name: String, settings: Settings) {
        self.name = name
        self.settings = settings
    }

    // MARK: - Asking

    mutating func open(resume: String, fork: Bool, at: String) -> [String] {
        var lines = [request("initialize", ["protocolVersion": 1,
                                            "clientInfo": ["name": "agent-wrapper", "version": WrapperVersion.current],
                                            "clientCapabilities": ["fs": ["readTextFile": false, "writeTextFile": false], "terminal": false]],
                             as: .initialize)]
        var params: [String: Any] = ["cwd": settings.folder,
                                     "mcpServers": (try? JSONSerialization.jsonObject(with: Data(settings.servers.utf8))) ?? [Any]()]
        if resume.isEmpty {
            lines.append(request("session/new", params, as: .session(resuming: false)))
        } else {
            params["sessionId"] = resume
            // `session/resume` doesn't tell the conversation again, as
            // `session/load` would: the driver has its rows.
            lines.append(request(fork ? "session/fork" : "session/resume", params, as: .session(resuming: !fork)))
            if !fork { sessionID = resume }
        }
        return lines
    }

    mutating func turn(_ text: String) -> [String] {
        prompting = true
        guard let sessionID, refused == nil else {
            held = text
            return []
        }
        return [request("session/prompt", ["sessionId": sessionID, "prompt": [["type": "text", "text": text]]], as: .prompt)]
    }

    /// The turn stopped. What it asked is answered "cancelled", as the
    /// protocol has it; the prompt's own answer then ends the turn. One not
    /// sent yet is let go of (`take` ends it with the session's answer).
    mutating func interrupt() -> [String] {
        guard prompting else { return [] }
        guard held == nil, let sessionID else {
            held = nil
            return []
        }
        let answers = asked.keys.sorted().map { Self.reply($0, ["outcome": ["outcome": "cancelled"]]) }
        asked = [:]
        return [Self.encode(["jsonrpc": "2.0", "method": "session/cancel", "params": ["sessionId": sessionID]])] + answers
    }

    /// Its commands are words of a turn (the protocol's slash commands).
    mutating func command(_ text: String) -> (lines: [String], notice: String?)? { nil }

    mutating func change(model: String, effort: String) -> [String] {
        if !model.isEmpty { settings.model = model }
        if !effort.isEmpty { settings.effort = effort }
        return choose(model: model, effort: effort)
    }

    /// The options asked for, where the session has them.
    private mutating func choose(model: String, effort: String) -> [String] {
        guard let sessionID else { return [] }
        var lines: [String] = []
        for (category, value) in [("model", model), ("thought_level", effort)] where !value.isEmpty {
            guard let option = options[category], option.values.contains(value) || category == "model" else { continue }
            lines.append(request("session/set_config_option", ["sessionId": sessionID, "configId": option.id, "value": value],
                                 as: .option(category, model: value)))
        }
        return lines
    }

    /// The driver's answer: this once, never for good. Where only "always"
    /// or "never" is offered, "cancelled": no rule is ever set.
    mutating func answer(_ id: String, _ decision: MCPRelay.Decision) -> [String] {
        guard let options = asked.removeValue(forKey: id) else { return [] }
        var allowed = false
        if case .allow = decision { allowed = true }
        return [Self.reply(id, Self.outcome(options, allowed: allowed))]
    }

    private static func outcome(_ options: [(id: String, kind: String)], allowed: Bool) -> [String: Any] {
        guard let option = options.first(where: { $0.kind == (allowed ? "allow_once" : "reject_once") }) else {
            return ["outcome": ["outcome": "cancelled"]]
        }
        return ["outcome": ["outcome": "selected", "optionId": option.id]]
    }

    /// Not yet: a copy of the session could act on its own, as nothing in
    /// the protocol makes one read-only.
    mutating func askSide(id: String, question: String, earlier: [(question: String, answer: String)]) -> (lines: [String], failure: String?) {
        ([], "\(name) can't be asked on the side yet.")
    }

    // MARK: - Hearing

    mutating func take(_ line: String) -> (events: [Event], lines: [String]) {
        guard let said = JSONText.object(line) else { return ([], []) }
        let params = said["params"] as? [String: Any] ?? [:]
        guard let method = said["method"] as? String else {
            guard let id = said["id"] as? Int, let request = requests.removeValue(forKey: id) else { return ([], []) }
            return replied(request, said["result"] as? [String: Any] ?? [:], error: (said["error"] as? [String: Any]).map(Self.words))
        }
        if let raw = said["id"], let id = JSONText.encode(raw) {
            guard method == "session/request_permission" else {
                return ([.notice("\(name) asked for \(method), which isn't offered")],
                        [Self.encode(["jsonrpc": "2.0", "id": raw, "error": ["code": -32601, "message": "agent-wrapper doesn't take \(method)"]])])
            }
            return permission(id, params)
        }
        guard method == "session/update", let update = params["update"] as? [String: Any],
              sessionID == nil || params["sessionId"] as? String == sessionID else { return ([], []) }
        return ((prompting ? saidLeftOut() : []) + updated(update), [])
    }

    /// The servers left out, told once, with the first turn's first words:
    /// as the session is made there may be no driver to hear it yet.
    private mutating func saidLeftOut() -> [Event] {
        guard !settings.leftOut.isEmpty else { return [] }
        defer { settings.leftOut = [] }
        let one = settings.leftOut.count == 1
        return [.said("\(name) doesn't have the tools of \(settings.leftOut.joined(separator: ", ")) here: "
            + "\(one ? "that server needs" : "those servers need") a token, which it isn't given.")]
    }

    private mutating func permission(_ id: String, _ params: [String: Any]) -> (events: [Event], lines: [String]) {
        let options = (params["options"] as? [[String: Any]] ?? []).compactMap { option in
            (option["optionId"] as? String).map { (id: $0, kind: option["kind"] as? String ?? "") }
        }
        guard settings.asks else { return ([], [Self.reply(id, Self.outcome(options, allowed: true))]) }
        let tool = params["toolCall"] as? [String: Any] ?? [:]
        let call = tool["toolCallId"] as? String ?? ""
        var known = calls[call] ?? Call()
        Self.read(tool, into: &known)
        asked[id] = options
        return ([.approval(id: id, tool: known.name, summary: known.title, inputJSON: known.input, toolUseID: call)], [])
    }

    private mutating func updated(_ update: [String: Any]) -> [Event] {
        switch update["sessionUpdate"] as? String {
        case "agent_message_chunk":
            guard let text = Self.text(update["content"]), !text.isEmpty else { return [] }
            var events = thoughtOver()
            let id = update["messageId"] as? String
            if let id, let message, message.id != id { events += messageOver() }
            if message == nil {
                message = (id ?? "acp-" + UUID().uuidString.lowercased(), "")
                events.append(.responding)
            }
            message?.text += text
            return events
        case "agent_thought_chunk":
            guard let text = Self.text(update["content"]), !text.isEmpty else { return [] }
            var events = messageOver()
            if thought.isEmpty { events.append(.thinking(true)) }
            thought += text
            return events
        case "tool_call", "tool_call_update":
            guard let id = update["toolCallId"] as? String else { return [] }
            return messageOver() + thoughtOver() + called(id, update)
        case "usage_update":
            guard let used = update["used"] as? Int else { return [] }
            return [.context(used: used, limit: update["size"] as? Int)]
        case "config_option_update":
            return configured(update["configOptions"])
        case "compaction_update":
            return update["status"] as? String == "completed" ? [.compacted] : []
        default:
            // The user's own words again, plans, commands, titles.
            return []
        }
    }

    /// A tool's call, begun or gone on: told when it begins and whenever
    /// its title or input is another, then its result and its end.
    private mutating func called(_ id: String, _ update: [String: Any]) -> [Event] {
        let before = calls[id]
        var call = before ?? Call()
        Self.read(update, into: &call)
        calls[id] = call
        var events: [Event] = []
        if before == nil || before?.title != call.title || before?.input != call.input {
            events.append(.toolStarted(id: id, name: call.name, label: call.title,
                                       input: JSONText.object(call.input).map { TranscriptDetail.Input($0) } ?? TranscriptDetail.Input(json: "{}")))
        }
        let status = update["status"] as? String
        if status == "completed" || status == "failed" {
            calls[id] = nil
            events.append(.toolOutput(.init(id: id + "-result", toolUseID: id, text: call.text, isError: status == "failed"), files: []))
            events.append(.toolFinished(id: id))
        }
        return events
    }

    /// What an update says of a call, over what was known of it.
    private static func read(_ update: [String: Any], into call: inout Call) {
        if let name = update["name"] as? String, !name.isEmpty {
            call.name = name
        } else if call.name.isEmpty || update["kind"] is String {
            // As Claude Code names them, which is how a driver shows them.
            call.name = switch update["kind"] as? String {
            case "read": "Read"
            case "edit", "delete", "move": "Edit"
            case "search": "Grep"
            case "execute": "Bash"
            case "fetch": "WebFetch"
            default: call.name.isEmpty ? "Tool" : call.name
            }
        }
        if let title = update["title"] as? String, !title.isEmpty { call.title = title }
        if call.title.isEmpty { call.title = call.name }
        if let input = update["rawInput"] as? [String: Any], let json = JSONText.encode(input) { call.input = json }
        let content = (update["content"] as? [[String: Any]] ?? []).compactMap { piece -> String? in
            switch piece["type"] as? String {
            case "content": text(piece["content"])
            case "diff": (piece["path"] as? String).map { "Changed \($0)" }
            default: nil
            }
        }
        if !content.isEmpty {
            call.text = content.joined(separator: "\n")
        } else if call.text.isEmpty, let output = update["rawOutput"], !(output is NSNull) {
            call.text = output as? String ?? JSONText.encode(output) ?? ""
        }
    }

    private mutating func messageOver() -> [Event] {
        guard let message else { return [] }
        self.message = nil
        return [.message(id: message.id, text: message.text)]
    }

    private mutating func thoughtOver() -> [Event] {
        guard !thought.isEmpty else { return [] }
        defer { thought = "" }
        return [.reasoning(thought), .thinking(false)]
    }

    private mutating func replied(_ request: Request, _ result: [String: Any], error: String?) -> (events: [Event], lines: [String]) {
        switch request {
        case .initialize:
            return (error.map { [.notice("\(name) didn't initialize: \($0)")] } ?? [], [])
        case .session(let resuming):
            if let error {
                let why = "\(name) could not \(resuming ? "resume the" : "start a") session: \(error)"
                refused = why
                guard prompting else { return ([.said(why)], []) }
                // One already on its way to a session that isn't there is
                // answered with an error of its own.
                guard held != nil || !resuming else { return ([.notice(why)], []) }
                held = nil
                return ([turnOver(error: why)], [])
            }
            var events: [Event] = []
            if let id = result["sessionId"] as? String {
                sessionID = id
                events.append(.session(id))
            }
            events += configured(result["configOptions"])
            var lines = choose(model: settings.model, effort: settings.effort)
            if let held {
                self.held = nil
                lines += turn(held)
            } else if prompting, !resuming {
                // Stopped before it was sent.
                events.append(turnOver(interrupted: true))
            }
            return (events, lines)
        case .prompt:
            var events = saidLeftOut() + messageOver() + thoughtOver()
            // A call it never ended ends with its turn.
            calls = [:]
            events += asked.keys.sorted().map { .withdrawn(id: $0) }
            asked = [:]
            switch (error, result["stopReason"] as? String) {
            case (let error?, _): events.append(turnOver(error: "\(name): \(error)"))
            case (_, "cancelled"): events.append(turnOver(interrupted: true))
            case (_, "refusal"): events.append(turnOver(error: "\(name) declined to go on."))
            case (_, "max_tokens"): events.append(turnOver(error: "\(name) stopped: its answer reached the model's limit."))
            case (_, "max_turn_requests"): events.append(turnOver(error: "\(name) stopped: the turn reached its limit of requests."))
            default: events.append(turnOver())
            }
            return (events, [])
        case .option(let category, let value):
            if let error {
                // It stays on the one it had.
                let stays: [Event] = category == "model" && !model.isEmpty ? [.model(model)] : []
                return ([.said("\(name) didn't take \(category == "model" ? "the model" : "the effort") \(value): \(error)")] + stays, [])
            }
            return (configured(result["configOptions"]), [])
        }
    }

    private mutating func turnOver(error: String? = nil, interrupted: Bool = false) -> Event {
        prompting = false
        return .turnEnded(error: error, interrupted: interrupted)
    }

    /// The session's options (`configOptions`): the model's and its
    /// effort's ids and values, by their category, and the model it is on.
    private mutating func configured(_ said: Any?) -> [Event] {
        guard let all = said as? [[String: Any]] else { return [] }
        var events: [Event] = []
        for option in all {
            guard let category = option["category"] as? String, ["model", "thought_level"].contains(category),
                  let id = option["id"] as? String, options[category] == nil || options[category]?.id == id else { continue }
            // Its values are in one list, or in groups of them.
            let listed = option["options"] as? [[String: Any]] ?? []
            let values = listed.flatMap { ($0["options"] as? [[String: Any]]) ?? [$0] }.compactMap { $0["value"] as? String }
            options[category] = (id, values)
            if category == "model", let now = option["currentValue"] as? String {
                model = now
                events.append(.model(now))
            }
        }
        return events
    }

    // MARK: - Its JSON

    /// A content block's words.
    private static func text(_ block: Any?) -> String? {
        (block as? [String: Any])?["text"] as? String
    }

    /// An error's words: a missing sign-in (-32000) with what to do.
    private static func words(_ error: [String: Any]) -> String {
        let said = error["message"] as? String ?? "it didn't say why"
        return error["code"] as? Int == -32000 ? "\(said). Please run /login" : said
    }

    private mutating func request(_ method: String, _ params: [String: Any], as kind: Request) -> String {
        let id = nextID
        nextID += 1
        requests[id] = kind
        return Self.encode(["jsonrpc": "2.0", "id": id, "method": method, "params": params])
    }

    /// The answer to a request of the agent's, under its id as it came.
    private static func reply(_ id: String, _ result: [String: Any]) -> String {
        encode(["jsonrpc": "2.0", "id": (try? JSONSerialization.jsonObject(with: Data(id.utf8), options: [.fragmentsAllowed])) ?? id, "result": result])
    }

    private static func encode(_ object: [String: Any]) -> String { CodexClient.encode(object) }
}
