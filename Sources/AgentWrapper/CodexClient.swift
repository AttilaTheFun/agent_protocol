import AgentProtocol
import Foundation

/// The wrapper's side of Codex's app server, as Visor's
/// CodexAppServerProcess drove it: `initialize`, then a thread started (or
/// resumed by id) at once, so the agent has its session before its first
/// message; each message a turn on that thread (`turn/start`), interrupted
/// in place (`turn/interrupt`), the thread kept for the next. What the
/// server says comes back as events for AgentCore, and what it asks (an
/// approval, a question) as an approval for the driver, answered under the
/// request's id. Each step returns the lines to write to the server's
/// stdin, in order.
struct CodexClient: Sendable {
    /// How the thread is started: from the agent's spec and launch.
    struct Settings: Sendable, Equatable {
        /// Where it works (the thread's `cwd`).
        var folder: String
        /// "never" when the agent acts; "on-request" when it asks.
        var approvalPolicy: String
        /// "danger-full-access" only when the agent acts in a container;
        /// else Codex's own "workspace-write" sandbox.
        var sandbox: String
        var model: String
        var effort: String
    }

    /// What the server said, for AgentCore.
    enum Event: Sendable, Equatable {
        /// The thread's id: the session, to resume by.
        case session(String)
        case model(String)
        case thinking(Bool)
        /// Words of the reply are coming.
        case responding
        case toolStarted(id: String, name: String, label: String, input: TranscriptDetail.Input)
        case toolFinished(id: String)
        /// A reasoning item's words.
        case reasoning(String)
        /// A tool item's result, and the files of pictures it looked at.
        case toolOutput(TranscriptDetail.Output, files: [String])
        case subagent(id: String, title: String, running: Bool)
        /// The agent's message, whole: a row.
        case message(id: String, text: String)
        /// A turn began that no message of ours asked for (Codex's goal,
        /// a review).
        case turnBegan
        /// The turn ended: in error, or interrupted.
        case turnEnded(error: String?, interrupted: Bool)
        case context(used: Int, limit: Int?)
        case compacted
        /// It compacts its context from now, until `compacted` or its
        /// turn's end.
        case compacting
        /// How the account is paid for.
        case account(plan: String, subscription: Bool)
        /// The account's limits, each update laid over those before.
        case limits([AgentProtocol_V1_UsageLimit])
        /// The thread's running total.
        case spent(AgentProtocol_V1_Usage)
        /// A side question's answer, or why there is none.
        case sideAnswer(id: String, answer: String?, failure: String?)
        /// Something to ask the driver, under `id` (the server's request's,
        /// as JSON), answered through `answer`.
        case approval(id: String, tool: String, summary: String, inputJSON: String, toolUseID: String)
        /// An approval asked no longer waits.
        case withdrawn(id: String)
        /// Something to say in the wrapper's log (there's nowhere else yet).
        case notice(String)
        /// Something for the session's user (WrapperMessage.notice): a command
        /// of Codex's that it refused.
        case said(String)
        /// The thread's goal, met: its objective.
        case goalMet(String)
        /// It takes turns now, having not (`isReady`).
        case ready
        /// Its conversation is refused for now: asked for again
        /// (`openAgain`) after a pause.
        case refusedForNow(String, again: Duration)
        /// Its conversation can't be carried on, and why: the agent ends.
        case unusable(String)
    }

    /// What a request of ours was, for its answer.
    private enum Request: Sendable {
        case initialize
        case thread(resuming: Bool)
        case turn
        case interrupt
        case command(String)
        /// `account/read` or `account/rateLimits/read`: what it holds is
        /// told as it comes (CodexLine.account, .rateLimits).
        case account
        /// A side question's copy of the thread (`thread/fork`), and the
        /// turn it asks there.
        case sideFork(id: String, prompt: String)
        case sideTurn(id: String)
        /// One whose answer means nothing (`thread/unsubscribe`).
        case ignored
    }

    /// What a request of the server's waits on.
    private enum Asked: Sendable {
        /// An approval: the server's method, which says how it's answered.
        case approval(method: String)
        /// request_user_input: each question's id, by its words.
        case questions([String: String])
    }

    var settings: Settings
    private(set) var threadID: String?
    /// The goal last said met (its objective): said once.
    var metGoal: String?
    /// The turn under way, once the server has said its id.
    private(set) var turnID: String?
    /// A turn asked for whose id hasn't come: an interrupt now is sent once
    /// it has (`turn/interrupt` names the turn).
    private var turnStarting = false
    private var interruptWhenStarted = false
    /// Whether it takes turns: not while the thread it resumes hasn't been
    /// given back, since a turn on a thread refused fails and is lost.
    private(set) var isReady = true
    /// How often the thread was refused as another process still writes it.
    private var refusals = 0
    /// A Codex on its way out holds its thread until it has ended: asked
    /// for this often, a pause apart, before it's given up on.
    static let refusalsAllowed = 30
    static let refusalPause = Duration.seconds(1)
    /// The words of a turn asked for before the thread had its id.
    private var held: String?
    /// The account's limits as said so far (updates are sparse).
    private var accountLimits: AccountUsage.CodexLimits?
    /// Side questions' copies of the thread while their turns run, by
    /// thread: the question's id, and what it has said so far.
    private var sides: [String: (id: String, answer: String?, failure: String?)] = [:]

    /// What a side question's copy of the thread is told besides the
    /// question (as Visor's host path tells it).
    static let sideInstructions = """
        This is a side question about the conversation so far, asked while the work goes on elsewhere. \
        Answer it briefly from what you already know, without running commands, using tools or changing anything.
        """
    private var nextID = 1
    private var requests: [Int: Request] = [:]
    /// What each tool item began as, for an approval of it.
    private var items: [String: (label: String, inputJSON: String)] = [:]
    private var asked: [String: Asked] = [:]

    init(settings: Settings) {
        self.settings = settings
    }

    /// Codex's questions to the user (request_user_input), which it offers
    /// outside plan mode only with this feature (under development since
    /// Codex 0.162); its warning about that isn't the user's to read.
    static let questionArguments = ["-c", "features.default_mode_request_user_input=true", "-c", "suppress_unstable_features_warning=true"]

    // MARK: - Asking

    /// The first lines: `initialize` (its experimental requests asked for:
    /// the questions are among them), then the thread, resumed by `resume`
    /// when it is one, else started; with `fork`, a copy of `resume`
    /// (`thread/fork`, through the turn `at` for a branch), whose id is the
    /// session's once it comes, as a new thread's is. Neither answer is to
    /// carry the thread's turns (`excludeTurns`), which nothing here reads:
    /// a long thread's are hundreds of megabytes on one line, and all that
    /// Codex says next waits behind it.
    mutating func open(resume: String, fork: Bool = false, at: String = "") -> [String] {
        var lines = [request("initialize", ["clientInfo": ["name": "agent-wrapper", "version": "1"],
                                            "capabilities": ["experimentalApi": true]], as: .initialize)]
        lines.append(Self.encode(["jsonrpc": "2.0", "method": "initialized", "params": [String: Any]()]))
        var params = threadParams()
        if resume.isEmpty {
            lines.append(request("thread/start", params, as: .thread(resuming: false)))
        } else if fork {
            params["threadId"] = resume
            params["excludeTurns"] = true
            if !at.isEmpty { params["lastTurnId"] = at }
            lines.append(request("thread/fork", params, as: .thread(resuming: false)))
        } else {
            threadID = resume
            isReady = false
            lines += openAgain()
        }
        return lines
    }

    /// The thread it resumes asked for (again).
    mutating func openAgain() -> [String] {
        guard let threadID, !isReady else { return [] }
        var params = threadParams()
        params["threadId"] = threadID
        params["excludeTurns"] = true
        return [request("thread/resume", params, as: .thread(resuming: true))]
    }

    /// A turn of `text`: now, or once the thread has its id.
    mutating func turn(_ text: String) -> [String] {
        turnStarting = true
        guard let threadID else {
            held = text
            return []
        }
        var params: [String: Any] = ["threadId": threadID, "input": [["type": "text", "text": text]]]
        if !settings.model.isEmpty { params["model"] = settings.model }
        if !settings.effort.isEmpty { params["effort"] = settings.effort }
        return [request("turn/start", params, as: .turn)]
    }

    /// The turn under way interrupted: now, or once it has its id.
    mutating func interrupt() -> [String] {
        if turnStarting, turnID == nil {
            interruptWhenStarted = true
            return []
        }
        interruptWhenStarted = false
        guard let threadID, let turnID else { return [] }
        return [request("turn/interrupt", ["threadId": threadID, "turnId": turnID], as: .interrupt)]
    }

    /// One of Codex's own commands, as requests on the thread (Visor's
    /// CodexAppServerProcess+Commands). A goal is set as the user's (Codex
    /// takes a change from anyone else as no authority of the user's).
    mutating func command(_ command: CodexCommand) -> (lines: [String], notice: String?) {
        guard let threadID, isReady else { return ([], "Codex's thread isn't ready yet: send the command again in a moment.") }
        func goal(_ change: [String: String]) -> [String] {
            var params: [String: Any] = ["threadId": threadID, "origin": "user"]
            for (key, value) in change { params[key] = value }
            return [request("thread/goal/set", params, as: .command("/goal"))]
        }
        switch command {
        case .showGoal:
            return ([], "where Codex's goal stands can't be shown through the wrapper yet")
        case .setGoal(let objective): return (goal(["objective": objective, "status": "active"]), nil)
        case .pauseGoal: return (goal(["status": "paused"]), nil)
        case .resumeGoal: return (goal(["status": "active"]), nil)
        case .clearGoal:
            return ([request("thread/goal/clear", ["threadId": threadID, "origin": "user"], as: .command("/goal clear"))], nil)
        case .compact:
            return ([request("thread/compact/start", ["threadId": threadID], as: .command("/compact"))], nil)
        case .review(let instructions):
            let target: [String: String] = instructions.map { ["type": "custom", "instructions": $0] } ?? ["type": "uncommittedChanges"]
            return ([request("review/start", ["threadId": threadID, "target": target, "delivery": "inline"], as: .command("/review"))], nil)
        }
    }

    /// The driver's answer to the approval `id`: its line, or none when it
    /// no longer waits. A command or a file change is accepted or declined
    /// (the older protocol's approved or denied); a question is answered
    /// with the driver's answers (AskUserQuestion's `answers`, by each
    /// question's words), or with none when it isn't.
    mutating func answer(_ id: String, _ decision: MCPRelay.Decision) -> [String] {
        guard let waiting = asked.removeValue(forKey: id) else { return [] }
        let result: [String: Any]
        switch waiting {
        case .approval(let method):
            var allowed = false
            if case .allow = decision { allowed = true }
            switch method {
            case "execCommandApproval", "applyPatchApproval": result = ["decision": allowed ? "approved" : "denied"]
            default: result = ["decision": allowed ? "accept" : "decline"]
            }
        case .questions(let ids):
            var byID: [String: Any] = [:]
            if case .allow(let updated) = decision, let answers = JSONText.object(updated)?["answers"] as? [String: Any] {
                for (words, answer) in answers {
                    guard let questionID = ids[words] else { continue }
                    let given = (answer as? String) ?? (answer as? [String])?.joined(separator: ", ") ?? "\(answer)"
                    byID[questionID] = ["answers": [given]]
                }
            }
            result = ["answers": byID]
        }
        return [Self.encode(["jsonrpc": "2.0", "id": Self.rawID(id), "result": result])]
    }

    // MARK: - Hearing

    /// A line from the server: what it means, and what to write back.
    mutating func take(_ line: String) -> (events: [Event], lines: [String]) {
        let (thread, said) = CodexLine.read(line)
        // The server's requests are answered whichever thread asks (a
        // subagent's approval too); its notifications are the thread's
        // own, or a subagent's, whose words are its own (its page reads
        // them from its rollout).
        let ours = thread == nil || threadID == nil || thread == threadID
        var events: [Event] = []
        var lines: [String] = []
        for output in said {
            // A side question's copy of the thread: its answer, kept apart
            // from the session's (its requests are answered as any other).
            if let thread, sides[thread] != nil {
                switch output {
                case .messageCompleted(_, let text):
                    sides[thread]?.answer = text
                    continue
                case .failure(let message):
                    sides[thread]?.failure = message
                    continue
                case .turnCompleted(_, let failure, _):
                    finishSide(thread, failure: failure, events: &events, lines: &lines)
                    continue
                case .reply, .approval, .questions, .asked, .resolved:
                    break
                default:
                    continue
                }
            }
            switch output {
            case .reply(let id, let thread, let turn, let model, let error):
                guard let request = requests.removeValue(forKey: id) else { continue }
                replied(request, thread: thread, turn: turn, model: model, error: error, events: &events, lines: &lines)
            case .approval(let rpcID, let approval):
                asked[rpcID] = .approval(method: approval.method)
                guard settings.approvalPolicy != "never" else {
                    // The agent acts without asking (the session skips
                    // permissions): Codex shouldn't ask, and one it asks
                    // anyway isn't the driver's to answer. Declined.
                    lines += answer(rpcID, .deny("This agent skips permissions."))
                    events.append(.notice("declined Codex's \(approval.method) (\(approval.summary)): the agent skips permissions"))
                    continue
                }
                var summary = approval.summary, input = approval.inputJSON
                if approval.tool == "Edit", let item = items[approval.item] {
                    // Its changes, as its item began.
                    if summary.isEmpty { summary = String(item.label.dropFirst("Edit: ".count)) }
                    if var merged = JSONText.object(item.inputJSON) {
                        for (key, value) in JSONText.object(input) ?? [:] { merged[key] = value }
                        input = JSONText.encode(merged) ?? input
                    }
                }
                events.append(.approval(id: rpcID, tool: approval.tool, summary: summary, inputJSON: input, toolUseID: approval.item))
            case .questions(let rpcID, let questions):
                // As Claude Code's AskUserQuestion, which is how a driver
                // shows questions; answered by each question's words.
                asked[rpcID] = .questions(Dictionary(questions.map { ($0.question, $0.id) }, uniquingKeysWith: { first, _ in first }))
                let input = JSONText.encode(["questions": questions.map(\.asked)]) ?? "{}"
                events.append(.approval(id: rpcID, tool: "AskUserQuestion", summary: questions.first?.question ?? "",
                                        inputJSON: input, toolUseID: ""))
            case .asked(let rpcID, let method):
                // Not taken through the wrapper: answered no, rather than
                // left hanging.
                let refusal: [String: Any] = switch method {
                case "mcpServer/elicitation/request": ["jsonrpc": "2.0", "id": Self.rawID(rpcID), "result": ["action": "decline"]]
                // More permissions: none granted.
                case "item/permissions/requestApproval": ["jsonrpc": "2.0", "id": Self.rawID(rpcID), "result": ["permissions": [String: Any]()]]
                default: ["jsonrpc": "2.0", "id": Self.rawID(rpcID), "error": ["code": -32601, "message": "agent-wrapper doesn't take \(method)"]]
                }
                lines.append(Self.encode(refusal))
                events.append(.notice("declined Codex's \(method)"))
            case .resolved(let rpcID):
                if asked.removeValue(forKey: rpcID) != nil { events.append(.withdrawn(id: rpcID)) }
            case _ where !ours:
                continue
            case .text:
                events.append(.responding)
            case .messageCompleted(let item, let text):
                if !text.isEmpty { events.append(.message(id: item, text: text)) }
            case .toolStarted(let id, let name, let label, let input):
                items[id] = (label, input)
                events.append(.toolStarted(id: id, name: name, label: label,
                                           input: JSONText.object(input).map { TranscriptDetail.Input($0) } ?? TranscriptDetail.Input(json: "{}")))
            case .reasoned(let words):
                events.append(.reasoning(words))
            case .output(let output, let files):
                events.append(.toolOutput(output, files: files))
            case .subagent(let id, let title, let running):
                events.append(.subagent(id: id, title: title, running: running))
            case .reasoningStarted:
                events.append(.thinking(true))
            case .itemCompleted(let id, let reasoning):
                events.append(reasoning ? .thinking(false) : .toolFinished(id: id))
            case .goal(let objective, let status):
                // Met: said once for each objective, however often it's told.
                guard ours, status == "complete", metGoal != objective else { continue }
                metGoal = objective
                events.append(.goalMet(objective))
            case .turnStarted(let id):
                // One Codex started itself is followed as one asked for.
                guard turnID != id else { continue }
                turnID = id
                let ourTurn = turnStarting
                turnStarting = false
                if interruptWhenStarted { lines += interrupt() }
                if !ourTurn { events.append(.turnBegan) }
            case .turnCompleted(_, let failure, let interrupted):
                turnID = nil
                turnStarting = false
                interruptWhenStarted = false
                items = [:]
                // A question or approval the turn asked waits no longer.
                for id in asked.keys.sorted() { events.append(.withdrawn(id: id)) }
                asked = [:]
                events.append(.turnEnded(error: failure, interrupted: interrupted))
            case .tokens(let used, let limit):
                events.append(.context(used: used, limit: limit))
            case .account(let plan, let subscription):
                events.append(.account(plan: plan, subscription: subscription))
            case .rateLimits(let update):
                let merged = update.merged(over: accountLimits)
                accountLimits = merged
                events.append(.limits(merged.limits))
            case .spent(let total):
                // A subagent's thread spends on its own count.
                if ours { events.append(.spent(total)) }
            case .compacted:
                events.append(.compacted)
            case .compacting:
                events.append(.compacting)
            case .failure(let message):
                events.append(.notice("Codex: \(message)"))
            }
        }
        return (events, lines)
    }

    /// A question on the side, as Visor's host path asks Codex: on a
    /// throwaway copy of the thread (`thread/fork`, ephemeral, its turns
    /// left out, read-only), a turn of its own there whose last message is
    /// the answer; the session's thread isn't touched. The lines to write,
    /// or why it can't be asked.
    mutating func askSide(id: String, question: String, earlier: [(question: String, answer: String)]) -> (lines: [String], failure: String?) {
        guard let threadID, isReady else { return ([], "Nothing to ask about yet: the conversation hasn't begun.") }
        var params = threadParams()
        params["threadId"] = threadID
        params["ephemeral"] = true
        params["excludeTurns"] = true
        params["sandbox"] = "read-only"
        params["developerInstructions"] = Self.sideInstructions
        return ([request("thread/fork", params, as: .sideFork(id: id, prompt: Self.sidePrompt(question, after: earlier)))], nil)
    }

    /// The question, after the ones asked on the side before it and their
    /// answers: each copy of the thread knows only the conversation.
    static func sidePrompt(_ question: String, after earlier: [(question: String, answer: String)]) -> String {
        let asked = earlier.map { "Q: \($0.question)\nA: \($0.answer)" }
        guard !asked.isEmpty else { return question }
        return "Asked on the side before this:\n\n" + asked.joined(separator: "\n\n") + "\n\nNow: " + question
    }

    /// A side question's copy of the thread is done: its answer told, and
    /// the copy let go (it was never written down).
    private mutating func finishSide(_ thread: String, failure: String?, events: inout [Event], lines: inout [String]) {
        guard let side = sides.removeValue(forKey: thread) else { return }
        if let answer = side.answer, !answer.isEmpty {
            events.append(.sideAnswer(id: side.id, answer: answer, failure: nil))
        } else {
            events.append(.sideAnswer(id: side.id, answer: nil, failure: failure ?? side.failure ?? "Codex gave no answer."))
        }
        lines.append(request("thread/unsubscribe", ["threadId": thread], as: .ignored))
    }

    /// The account's reads, once the thread is there (as Visor's host path
    /// asks them): how it's paid for, and its limits.
    private mutating func accountReads() -> [String] {
        [request("account/read", [String: Any](), as: .account),
         request("account/rateLimits/read", ["excludeResetCreditDetails": true], as: .account)]
    }

    private mutating func replied(_ request: Request, thread: String?, turn: String?, model: String?, error: String?,
                                  events: inout [Event], lines: inout [String]) {
        switch request {
        case .initialize:
            if let error { events.append(.notice("Codex didn't initialize: \(error)")) }
        case .thread(let resuming):
            if let model, !model.isEmpty { events.append(.model(model)) }
            if resuming {
                if let error {
                    refusals += 1
                    if error.contains("active writer"), refusals < Self.refusalsAllowed {
                        events.append(.refusedForNow("Codex: \(error)", again: Self.refusalPause))
                    } else {
                        events.append(.unusable("Codex could not resume the thread: \(error)"))
                    }
                    return
                }
                isReady = true
                events.append(.ready)
                lines += accountReads()
                return
            }
            guard let thread else {
                let why = "Codex: \(error ?? "could not start a thread")"
                events.append(.notice(why))
                if held != nil {
                    held = nil
                    turnStarting = false
                    interruptWhenStarted = false
                    events.append(.turnEnded(error: why, interrupted: false))
                }
                return
            }
            threadID = thread
            events.append(.session(thread))
            if let text = held {
                held = nil
                let interrupting = interruptWhenStarted
                lines += self.turn(text)
                interruptWhenStarted = interrupting
            }
            lines += accountReads()
        case .turn:
            if let turn {
                guard turnID != turn else { break }
                turnID = turn
                turnStarting = false
                if interruptWhenStarted { lines += interrupt() }
            } else if let error {
                turnStarting = false
                interruptWhenStarted = false
                events.append(.turnEnded(error: "Codex: \(error)", interrupted: false))
            }
        case .interrupt:
            if let error { events.append(.notice("Codex didn't take the interrupt: \(error)")) }
        case .account, .ignored:
            // An API key's account has no limits to read: nothing to tell.
            break
        case .sideFork(let id, let prompt):
            guard let thread else {
                events.append(.sideAnswer(id: id, answer: nil, failure: "Codex could not ask on the side: \(error ?? "no thread came back")"))
                return
            }
            sides[thread] = (id, nil, nil)
            lines.append(self.request("turn/start", ["threadId": thread, "input": [["type": "text", "text": prompt]]], as: .sideTurn(id: id)))
        case .sideTurn(let id):
            guard let error, let thread = sides.first(where: { $0.value.id == id })?.key else { return }
            finishSide(thread, failure: error, events: &events, lines: &lines)
        case .command(let name):
            // A refusal is the user's to see; a command taken, the log's.
            if let error { events.append(.said("Codex didn't take \(name): \(error)")) } else { events.append(.notice("Codex took \(name)")) }
        }
    }

    private func threadParams() -> [String: Any] {
        var params: [String: Any] = ["cwd": settings.folder, "approvalPolicy": settings.approvalPolicy, "sandbox": settings.sandbox]
        if !settings.model.isEmpty { params["model"] = settings.model }
        return params
    }

    private mutating func request(_ method: String, _ params: [String: Any], as kind: Request) -> String {
        let id = nextID
        nextID += 1
        requests[id] = kind
        return Self.encode(["jsonrpc": "2.0", "id": id, "method": method, "params": params])
    }

    /// A request id as it came (JSON), as a value to answer under.
    private static func rawID(_ id: String) -> Any {
        (try? JSONSerialization.jsonObject(with: Data(id.utf8), options: [.fragmentsAllowed])) ?? id
    }

    static func encode(_ object: [String: Any]) -> String {
        let data = (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])) ?? Data()
        return String(decoding: data, as: UTF8.self)
    }
}
