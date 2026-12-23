import AgentProtocol
import Foundation

/// The wrapper's side of `pi --mode rpc`: one process per session, commands a
/// line on its stdin (each with an id, its answer correlated by that id), the
/// run's events a line on its stdout. A
/// message is a `prompt`; the run ends at `agent_settled`; the process stays
/// up, so the next message carries on in it. What pi says comes back as events
/// for AgentCore, and what the wrapper must write back beside them. Each step
/// returns the lines to write to pi's stdin, in order.
struct PiClient: Sendable {
    /// How the session is started: from the agent's spec and launch.
    struct Settings: Sendable, Equatable {
        /// The model, "provider/id" as pi names one (empty: pi's own).
        var model: String
        /// A thinking level (pi's `--thinking`).
        var effort: String
        /// Whether the launch turned the extension's gate on
        /// (`VISOR_APPROVALS`): then a `confirm` dialog is the gate asking
        /// permission for a tool, and is the driver's to answer; with the gate
        /// off, every dialog is cancelled as it arrives.
        var approvals = false
    }

    /// What pi said, for AgentCore.
    enum Event: Sendable, Equatable {
        /// The session the process is in: `get_state`'s, after a fork too.
        case session(String)
        case model(String)
        /// The window the model runs: `get_state`'s, and `set_model`'s for the
        /// model it takes.
        case contextWindow(Int)
        /// The level the model took, which may be less than the one asked for.
        case thinkingLevel(String)
        /// A run began: one asked for, or one pi began itself.
        case turnBegan
        /// Words of the reply are coming.
        case responding
        case text(String)
        case thinking
        case toolStarted(id: String, name: String, label: String, input: TranscriptDetail.Input)
        case toolFinished(id: String)
        /// A tool's result, as its row.
        case output(TranscriptDetail.Output)
        /// The assistant's message ended: the tokens its request carried.
        case messageEnd(used: Int)
        /// What that request spent: its tokens and what pi priced it at.
        case spent(AgentProtocol_V1_Usage)
        case compacting
        case compacted(before: Int, after: Int?)
        /// The run settled: nothing more runs for it.
        case settled(aborted: Bool)
        /// The prompt was pi's own command: no run began, and none will.
        case handled
        /// pi refused the prompt: no run began, so none will settle.
        case promptFailed(String)
        /// Something to tell the session's user, and to say in the wrapper's log.
        case notice(String)
        /// The gate asks permission for a tool: a `confirm` dialog the driver
        /// is asked about, by the dialog's id. Its answer is written back as
        /// `confirmed` (PiClient.answer), or `cancelled` (PiClient.cancel).
        case approval(id: String, tool: String, summary: String)
        case failure(String)
    }

    /// What a request of ours was, for its answer.
    private enum Request: Sendable {
        case state
        case prompt
        case abort
        case model
        case effort
        case compact
    }

    var settings: Settings
    private(set) var session: String?
    /// Whether the run under way has said any words yet: its first text delta
    /// is what makes it "responding".
    private var streamed = false
    private var nextID = 1
    private var requests: [String: Request] = [:]
    /// The gate's dialogs the driver is being asked about, in the order they
    /// came: their id, tool and summary. A dialog answered or cancelled is
    /// gone; one the turn's end finds gone from pi is dropped with it.
    private var dialogs: [(id: String, tool: String, summary: String)] = []

    init(settings: Settings) {
        self.settings = settings
    }

    // MARK: - Asking

    /// The first lines: `get_state`, which says the session, the model and the
    /// window it runs. A fork from a point is not asked for here: the launch
    /// refuses it (`HarnessLaunch.pi`), so the rpc command had no caller.
    mutating func open() -> [String] {
        [request("get_state", [:], as: .state)]
    }

    /// A turn of `text`.
    mutating func prompt(_ text: String) -> [String] {
        streamed = false
        return [request("prompt", ["message": text], as: .prompt)]
    }

    /// The run under way aborted. `abort` waits for the session to be idle, so
    /// every dialog open is cancelled first (PiClient.cancel): an unanswered
    /// one holds it off for good.
    mutating func abort() -> [String] {
        [request("abort", [:], as: .abort)]
    }

    /// The run under way interrupted: every dialog the driver still waits on
    /// is cancelled first, then `abort` — measured as the only order that
    /// works (an open dialog holds `abort` off for as long as it is open).
    mutating func interrupt() -> [String] {
        cancelDialogs() + abort()
    }

    /// An open dialog's answer: none. pi waits on it before it settles, and
    /// the wrapper has no one to ask.
    static func cancel(dialog id: String) -> String {
        encode(["type": "extension_ui_response", "id": id, "cancelled": true])
    }

    /// The driver's answer to the gate's dialog `id`: allow or deny, as the
    /// `confirmed` the extension's `ctx.ui.confirm` returns. Nothing once the
    /// dialog is gone (the turn ended, or the harness did).
    mutating func answer(dialog id: String, allow: Bool) -> [String] {
        guard let place = dialogs.firstIndex(where: { $0.id == id }) else { return [] }
        dialogs.remove(at: place)
        return [Self.encode(["type": "extension_ui_response", "id": id, "confirmed": allow])]
    }

    /// A dialog of the gate's the driver no longer waits on (its deadline
    /// passed, or there was no driver to ask): cancelled, which the extension
    /// reads as a no.
    mutating func cancel(dialog id: String) -> [String] {
        guard let place = dialogs.firstIndex(where: { $0.id == id }) else { return [] }
        dialogs.remove(at: place)
        return [Self.cancel(dialog: id)]
    }

    /// Every dialog the gate's still open, cancelled: the turn ended (pi
    /// resolved a dialog with its own timeout), or the harness is ending.
    mutating func cancelDialogs() -> [String] {
        let open = dialogs.map(\.id)
        dialogs.removeAll()
        return open.map(Self.cancel(dialog:))
    }

    /// What a confirm dialog is about: the tool the gate's title names
    /// ("Visor: allow bash?", `HarnessLaunch.piApprovalTitle`), and the
    /// command or file it gave as the message. Another extension's confirm
    /// has no such title: its title is the tool, and its message the summary.
    static func approval(_ dialog: PiLine.Dialog) -> (tool: String, summary: String) {
        let title = dialog.title ?? ""
        var tool = title
        if title.hasPrefix(HarnessLaunch.piApprovalTitle), title.hasSuffix("?") {
            tool = String(title.dropFirst(HarnessLaunch.piApprovalTitle.count).dropLast())
        }
        let message = dialog.message ?? ""
        return (tool.isEmpty ? dialog.method : tool, PiLine.firstLine(message.isEmpty ? title : message))
    }

    /// The model for the turns from now, live: pi takes it as the provider and
    /// the id apart, which is how the wrapper's "provider/id" is written. One
    /// that isn't is left as it is, with why.
    mutating func setModel(_ model: String) -> (lines: [String], notice: String?) {
        guard let slash = model.firstIndex(of: "/"), slash != model.startIndex, model.index(after: slash) != model.endIndex
        else { return ([], "pi's model is provider/id, and \"\(model)\" isn't: its model is left as it is") }
        settings.model = model
        return ([request("set_model", ["provider": String(model[..<slash]), "modelId": String(model[model.index(after: slash)...])],
                         as: .model)], nil)
    }

    /// The thinking level for the turns from now, live. pi clamps it to what
    /// the model takes, and says which level that was
    /// (`thinking_level_changed`).
    mutating func setThinkingLevel(_ level: String) -> [String] {
        settings.effort = level
        return [request("set_thinking_level", ["level": level], as: .effort)]
    }

    /// pi's own compaction (`/compact`).
    mutating func compact() -> [String] {
        [request("compact", [:], as: .compact)]
    }

    // MARK: - Hearing

    /// A line from pi: what it means, and what to write back.
    mutating func take(_ line: String) -> (events: [Event], lines: [String]) {
        var events: [Event] = []
        var lines: [String] = []
        for read in PiLine.read(line) {
            switch read {
            case .reply(let reply):
                replied(reply, events: &events)
            case .dialog(let dialog):
                // A confirm is the gate asking permission for a tool while the
                // agent asks before acting: the driver's to answer. Every
                // other dialog is one of pi's own extensions asking its user,
                // which the wrapper has no way to show: answered with a no, so
                // it can't hold `abort` off.
                if settings.approvals, dialog.method == "confirm" {
                    let (tool, summary) = Self.approval(dialog)
                    dialogs.append((id: dialog.id, tool: tool, summary: summary))
                    events.append(.approval(id: dialog.id, tool: tool, summary: summary))
                    break
                }
                lines.append(Self.cancel(dialog: dialog.id))
                events.append(.notice("one of pi's extensions asked a question, which the wrapper can't show: cancelled"))
            case .event(let event):
                heard(event, events: &events)
            }
        }
        return (events, lines)
    }

    private mutating func replied(_ reply: PiLine.Reply, events: inout [Event]) {
        guard let id = reply.id, let request = requests.removeValue(forKey: id) else {
            // A line pi couldn't parse is answered without an id: a no has
            // nowhere else to be said.
            if !reply.success { events.append(.failure("pi: \(reply.error ?? "\(reply.command) failed")")) }
            return
        }
        guard reply.success else {
            // A prompt it didn't take began no run, so nothing will settle
            // for it: the turn's end is the core's to tell.
            let failure = "pi: \(reply.error ?? "\(reply.command) failed")"
            events.append(request == .prompt ? .promptFailed(failure) : .failure(failure))
            return
        }
        switch request {
        case .state:
            if let session = reply.sessionID, !session.isEmpty {
                self.session = session
                events.append(.session(session))
            }
            if let model = reply.model, !model.isEmpty {
                settings.model = model
                events.append(.model(model))
            }
            if let window = reply.contextWindow, window > 0 { events.append(.contextWindow(window)) }
            if let level = reply.thinkingLevel, !level.isEmpty, level != settings.effort {
                settings.effort = level
                events.append(.thinkingLevel(level))
            }
        case .model:
            if let model = reply.model, !model.isEmpty { events.append(.model(model)) }
            // The answer is the model it now runs, and the window that model has.
            if let window = reply.contextWindow, window > 0 { events.append(.contextWindow(window)) }
        case .prompt:
            // "handled": one pi took as a command of its own, so no run began
            // and none will. Waiting for a settle would wait for ever.
            if reply.disposition == "handled" { events.append(.handled) }
        case .abort, .effort, .compact:
            break
        }
    }

    private mutating func heard(_ event: PiLine.Event, events: inout [Event]) {
        switch event {
        case .agentStart:
            streamed = false
            events.append(.turnBegan)
        case .settled(let aborted):
            streamed = false
            events.append(.settled(aborted: aborted))
        case .textDelta(let text):
            if !streamed {
                streamed = true
                events.append(.responding)
            }
            events.append(.text(text))
        case .thinking(let thinking):
            if thinking { events.append(.thinking) }
        case .toolStart(let id, let name, let label, let inputJSON):
            // Through `Input.init(_:)`, as Claude's and Codex's calls are, so a
            // tool given a whole file write can't send a row of its size.
            events.append(.toolStarted(id: id, name: name, label: label,
                                       input: JSONText.object(inputJSON).map { TranscriptDetail.Input($0) }
                                           ?? TranscriptDetail.Input(json: "{}")))
        case .toolEnd(let id, let output):
            events.append(.toolFinished(id: id))
            events.append(.output(output))
        case .messageEnd(let used, let model):
            if let model, !model.isEmpty {
                settings.model = model
                events.append(.model(model))
            }
            // The next message's words are a beginning of their own, and are
            // told as one.
            streamed = false
            events.append(.messageEnd(used: used))
        case .spent(let spend):
            events.append(.spent(spend))
        case .compactionStart:
            events.append(.compacting)
        case .compactionEnd(let before, let after):
            events.append(.compacted(before: before, after: after))
        case .thinkingLevel(let level):
            settings.effort = level
            events.append(.thinkingLevel(level))
        case .extensionError(let message):
            events.append(.notice(message))
        case .failure(let message):
            events.append(.failure(message))
        }
    }

    /// Nothing asked of it is answered from now: its process is gone.
    mutating func abandon() {
        requests = [:]
        dialogs.removeAll()
        streamed = false
    }

    // MARK: - The line

    private mutating func request(_ command: String, _ fields: [String: Any], as request: Request) -> String {
        let id = String(nextID)
        nextID += 1
        requests[id] = request
        var object: [String: Any] = ["id": id, "type": command]
        for (key, value) in fields { object[key] = value }
        return Self.encode(object)
    }

    static func encode(_ object: [String: Any]) -> String {
        let data = (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])) ?? Data()
        return String(decoding: data, as: UTF8.self)
    }
}
