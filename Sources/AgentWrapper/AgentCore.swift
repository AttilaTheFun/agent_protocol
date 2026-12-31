import AgentProtocol
import Foundation

/// One agent, under its harness: its conversation's rows, what it is doing,
/// the messages waiting for its turn to end, and everyone watching. A
/// message sent while it works waits; each turn's end takes the next.
public actor AgentCore {
    public let agent: AgentProtocol_V1_AgentID
    public let spec: AgentProtocol_V1_AgentSpec
    /// The effort asked for, its spec's until a model change says another
    /// (changeModel): Claude's takes effect at its next launch alone.
    public private(set) var effort: String
    private let launch: HarnessLaunch
    private let log: @Sendable (String) -> Void

    private var process: Process?
    private var input: FileHandle?
    private var rows: [AgentProtocol_V1_TranscriptEntry] = []
    private var places: [String: Int] = [:]
    private var now = AgentProtocol_V1_EphemeralState()
    private var waiting: [(id: String, text: String)] = []
    private var session = ""
    /// Claude's goals met, read from its log at each turn's end (its stream
    /// says nothing of them).
    private var claudeGoals = ClaudeGoals(folder: ResumePreparation.claudeFolder())
    private var endedBecause: String?
    /// Whether its harness was asked to end: no message begins from then
    /// on, even as the turn under way ends. The harness would never do it.
    private var stopping = false
    /// Why the wrapper ends its harness itself: said as the agent's end.
    private var unusableBecause: String?
    /// Whether the conversation was refused for now, and said so in the log.
    private var refusalLogged = false
    private var watchers: [UUID: AsyncStream<WrapperOutput>.Continuation] = [:]
    private var endWaiters: [CheckedContinuation<String, Never>] = []
    /// The built-in echo harness: no process, each message answered here.
    private var echoing = false
    /// The echo harness's turn under way: its message's id.
    private var echoTurn: String?
    /// Interrupts sent to the harness, by request id, not yet answered.
    private var interrupts: Set<String> = []
    /// Model changes sent to Claude and not yet answered: the model each
    /// asks for, by its request's id (changeModel).
    private var modelChanges: [String: String] = [:]
    /// The model of Claude's last message, and, from a change of model until
    /// the next turn or another model's message, the one it was changed
    /// from: a message of its still on the way isn't a fall back to it.
    private var answeredBy = ""
    private var changedFrom: String?
    /// Side questions sent to Claude and not yet answered: each one's id,
    /// by its control request's.
    private var sideQuestions: [String: String] = [:]
    /// The memory guard (MemoryGuard): its limit, and what it last told.
    private var memoryGuard: MemoryGuard
    /// The session's own group, if it has one, what the kernel ended in it,
    /// and how many of those are told.
    private let group: SessionGroup?
    private let kernelKills: KernelKills?
    private var killsTold: UInt64
    /// A new limit the group holds too much for yet.
    private var lowerLimit: UInt64?
    /// How often the harness and what it runs are weighed.
    private let memoryInterval: Duration
    /// When the harness last wrote a line, or was given a turn; and how
    /// long after it the turn is said to be quiet
    /// (EphemeralState.quiet_since).
    private var heard: (at: Date, clock: ContinuousClock.Instant) = (Date(), .now)
    private let quietAfter: Duration
    /// Where the harness's approvals and questions wait, whichever asked.
    private let relay: MCPRelay?
    /// Whether the turn under way was interrupted: its end (Claude's
    /// "error_during_execution") is then the interrupt, not an error.
    private var interrupted = false
    /// A hand-back's return (handBack): run once the harness has ended,
    /// before the end is told.
    private var handingBack: (@Sendable (_ sessionID: String) async -> Void)?
    /// Whether the harness has ended and its end waits on the hand-back.
    private var awaitingReturn = false
    /// Whether the harness says as they begin what its blocks are
    /// (`--include-partial-messages`): then thinking and responding are
    /// theirs alone, and a whole message's blocks, which come after they
    /// end, say nothing of them.
    private var streaming = false
    /// Whether the harness has had a turn: Claude Code says its init again
    /// as each turn begins, and once one has, an init while it is free is
    /// a turn it began itself (a background command's end, a goal's next
    /// step) rather than its start.
    private var hadTurn = false
    /// The tool calls of the turn under way whose results have come: a
    /// whole message naming one again doesn't start it again.
    private var finished: Set<String> = []
    /// A harness that speaks JSON-RPC (Codex's app server, an ACP agent).
    private var client: (any HarnessClient)?
    /// The commands taken as requests (Codex's), by their messages' ids: a
    /// resend is taken once.
    private var commandsTaken: Set<String> = []
    /// The approvals `client` asked of the driver: the relay's id for each,
    /// by its request's.
    private var clientAsks: [String: String] = [:]
    /// Where a harness's own approvals go (MCPRelay.ask), in order.
    private let approvals: AsyncStream<ApprovalStep>.Continuation?
    /// How many blocks of each message have come (a row's id is its
    /// message's and its place there), and the thinking each holds for
    /// its next row: of the turn under way.
    private var blocks: [String: Int] = [:]
    private var thoughts: [String: String] = [:]
    /// The file each Read call read, by its id: its result's pictures are
    /// named by it.
    private var readFiles: [String: String] = [:]
    /// Codex's run of assistant items (its message, as Visor's reading of
    /// its rollout makes one): the first item's id, until a result or a
    /// turn of the user's ends it; and its reasoning, for the next row.
    private var codexRun: String?
    private var codexThought = ""
    /// The pictures rows name, kept for the connections to come (sent
    /// before their rows: DriverLink), oldest first, up to
    /// TranscriptDetail.imagesKept bytes.
    private var pictures: [String: (picture: TranscriptDetail.Picture, reference: AgentProtocol_V1_ImageReference)] = [:]
    private var pictureOrder: [String] = []
    private var pictureBytes = 0

    /// An approval asked of the relay, or withdrawn: one at a time, in order.
    private enum ApprovalStep: Sendable {
        case ask(id: String, tool: String, summary: String, inputJSON: String, toolUseID: String,
                 answer: @Sendable (MCPRelay.Decision) -> Void)
        case withdraw(String)
    }

    /// Why a harness didn't start.
    public enum Problem: Error, Equatable, CustomStringConvertible {
        /// Its working directory couldn't be made: the folder, and why.
        case folderNotMade(String, String)
        /// Its program didn't start because its working directory isn't
        /// there (Foundation on Linux says only "no such file", naming the
        /// program): the folder, the program, and the error.
        case folderMissing(String, program: String, String)
        /// Its program didn't start, in a folder that is there.
        case notStarted(program: String, folder: String, String)

        public var description: String {
            switch self {
            case .folderNotMade(let folder, let why): "its working directory \(folder) can't be made: \(why)"
            case .folderMissing(let folder, let program, let why):
                "its working directory \(folder) isn't there, so \(program) didn't start: \(why)"
            case .notStarted(let program, let folder, let why):
                "\(program) didn't start\(folder.isEmpty ? "" : " in \(folder)"): \(why)"
            }
        }
    }

    /// `approvals` is where a harness's own approvals are asked (Codex's,
    /// over its app server): the relay that asks Claude's of the driver.
    /// With none, they are declined.
    public init(agent: AgentProtocol_V1_AgentID, spec: AgentProtocol_V1_AgentSpec, launch: HarnessLaunch, approvals relay: MCPRelay? = nil,
                memoryInterval: Duration = .seconds(5), quietAfter: Duration = .seconds(180), group: SessionGroup? = nil, log: @escaping @Sendable (String) -> Void = { _ in }) {
        self.agent = agent
        self.spec = spec
        memoryGuard = MemoryGuard(limit: spec.memoryLimit)
        self.memoryInterval = memoryInterval
        self.quietAfter = quietAfter
        self.relay = relay
        self.group = group
        kernelKills = group.map { KernelKills(group: $0.name) }
        killsTold = group?.kills ?? 0
        effort = spec.effort
        self.launch = launch
        self.log = log
        now.model = spec.model
        if let relay {
            let (steps, continuation) = AsyncStream<ApprovalStep>.makeStream()
            approvals = continuation
            Task {
                for await step in steps {
                    switch step {
                    case .ask(let id, let tool, let summary, let inputJSON, let toolUseID, let answer):
                        await relay.ask(id: id, tool: tool, summary: summary, inputJSON: inputJSON, toolUseID: toolUseID, answer: answer)
                    case .withdraw(let id):
                        await relay.withdraw(asked: id)
                    }
                }
            }
        } else {
            approvals = nil
        }
    }

    /// The harness started in its working directory (made first, with any
    /// folders above it, when it isn't there: a fresh job's folder under
    /// AGENT_SESSIONS_DIR is), and the spec's prompt sent when it has one.
    public func start() throws {
        if launch.isEcho {
            session = "echo-" + UUID().uuidString.lowercased()
            echoing = true
            tell(.sessionID(session))
            if !spec.prompt.isEmpty { _ = send(id: UUID().uuidString.lowercased(), text: spec.prompt) }
            return
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: launch.executable)
        process.arguments = launch.arguments
        process.environment = HarnessLaunch.environment(from: ProcessInfo.processInfo.environment)
            .merging(launch.environment) { $1 }
        let folder = spec.workingDirectory
        if !folder.isEmpty {
            do {
                try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
            } catch {
                throw Problem.folderNotMade(folder, "\(error)")
            }
            process.currentDirectoryURL = URL(fileURLWithPath: folder, isDirectory: true)
        }
        let stdin = Pipe(), stdout = Pipe(), stderr = Pipe()
        process.standardInput = stdin
        process.standardOutput = stdout
        process.standardError = stderr
        let lines = AsyncStream<String>.makeStream()
        let splitter = LineSplitter()
        let lastWords = LastWords()
        stdout.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            if data.isEmpty {
                handle.readabilityHandler = nil
                lastWords.finish()
                lines.continuation.finish()
                return
            }
            lastWords.add(answer: data)
            for line in splitter.add(data) { lines.continuation.yield(line) }
        }
        let log = self.log
        stderr.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            if data.isEmpty {
                handle.readabilityHandler = nil
                lastWords.finish()
            } else {
                lastWords.add(data)
                log("harness: " + String(decoding: data, as: UTF8.self))
            }
        }
        process.terminationHandler = { [weak self] ended in
            let status = ended.terminationStatus
            Task { await self?.harnessEnded(status: status, saying: status == 0 ? "" : await lastWords.said()) }
        }
        do {
            try process.run()
        } catch {
            stdout.fileHandleForReading.readabilityHandler = nil
            stderr.fileHandleForReading.readabilityHandler = nil
            var isFolder: ObjCBool = false
            if !folder.isEmpty, !(FileManager.default.fileExists(atPath: folder, isDirectory: &isFolder) && isFolder.boolValue) {
                throw Problem.folderMissing(folder, program: launch.executable, "\(error)")
            }
            throw Problem.notStarted(program: launch.executable, folder: folder, "\(error)")
        }
        self.process = process
        input = stdin.fileHandleForWriting
        let pid = process.processIdentifier
        Task { [weak self] in
            while let self, await self.guardMemory(of: pid) {
                try? await Task.sleep(for: self.memoryInterval)
            }
        }
        Task { [weak self] in
            while let self, await self.watchQuiet() {
                try? await Task.sleep(for: self.quietAfter / 18)
            }
        }
        let place = folder.isEmpty ? FileManager.default.currentDirectoryPath : folder
        var opening: (any HarnessClient)?
        if let settings = launch.codex {
            opening = CodexClient(settings: .init(folder: place, approvalPolicy: settings.approvalPolicy, sandbox: settings.sandbox,
                                                  model: spec.model, effort: spec.effort))
        } else if let acp = launch.acp {
            opening = ACPClient(name: acp.name, settings: .init(folder: place, asks: !spec.skipPermissions, model: spec.model,
                                                                effort: spec.effort, servers: acp.servers, leftOut: acp.leftOut))
        }
        if var client = opening {
            // It says what it does as it begins, as Claude's partial
            // messages do.
            streaming = true
            write(client.open(resume: spec.resumeSessionID, fork: spec.forkSession, at: spec.forkAt))
            self.client = client
            // A fork's session is the copy's, said once it is made.
            if !spec.resumeSessionID.isEmpty, !spec.forkSession {
                session = spec.resumeSessionID
                tell(.sessionID(session))
            }
        }
        Task { [weak self] in
            for await line in lines.stream { await self?.take(line) }
        }
        if !spec.prompt.isEmpty { _ = send(id: UUID().uuidString.lowercased(), text: spec.prompt) }
    }

    /// Words for the agent: now when it is free, else at its turn's end.
    /// Whether they wait.
    @discardableResult
    public func send(id: String, text: String) -> Bool {
        guard endedBecause == nil else { return false }
        guard !rows.contains(where: { $0.id == id }), !commandsTaken.contains(id), !waiting.contains(where: { $0.id == id }) else { return now.busy }
        if let (lines, notice) = client?.command(text) {
            // The harness's own command: a request now, busy or not, and no turn.
            commandsTaken.insert(id)
            // Why it went nowhere (the thread not ready yet, say): the user's to see.
            if let notice {
                log(notice)
                tell(.notice(notice))
            }
            write(lines)
            return false
        }
        if now.busy || stopping || client?.isReady == false {
            waiting.append((id, text))
            now.queued = waiting.map(\.text)
            tell(.state(now))
            return true
        }
        begin(id: id, text: text)
        return false
    }

    /// The turn under way stopped, the harness kept for the next message
    /// (a message waiting begins once it has stopped). Claude is sent a
    /// A question on the side (DriverMessage.side_question), answered from
    /// the conversation so far without touching it, its answer told
    /// (WrapperOutput.sideAnswer) by the question's id: Claude's
    /// `side_question` control request, as Visor's host path asks it;
    /// Codex's ephemeral copy of the thread, a turn of its own there
    /// (CodexClient.askSide). One that can't be asked is answered with
    /// why.
    public func askSide(_ asked: AgentProtocol_V1_SideQuestion) {
        let earlier = asked.earlier.map { (question: $0.question, answer: $0.answer) }
        guard endedBecause == nil else { return sideAnswered(asked.id, answer: nil, failure: "The agent has ended.") }
        if echoing { return sideAnswered(asked.id, answer: "echo: " + asked.question, failure: nil) }
        if let (lines, failure) = client?.askSide(id: asked.id, question: asked.question, earlier: earlier) {
            if let failure { return sideAnswered(asked.id, answer: nil, failure: failure) }
            write(lines)
            return
        }
        guard let input else { return sideAnswered(asked.id, answer: nil, failure: "The agent isn't running.") }
        let request = "side-" + UUID().uuidString.lowercased()
        sideQuestions[request] = asked.id
        do {
            try input.write(contentsOf: Data((ClaudeLine.sideQuestion(requestID: request, question: asked.question, earlier: earlier) + "\n").utf8))
        } catch {
            sideQuestions[request] = nil
            sideAnswered(asked.id, answer: nil, failure: "The question couldn't be sent: \(error)")
        }
    }

    private func sideAnswered(_ id: String, answer: String?, failure: String?) {
        tell(.sideAnswer(.with {
            $0.id = id
            $0.answer = answer ?? ""
            $0.failure = answer == nil ? (failure ?? "No answer came.") : ""
        }))
    }

    /// The harness and what it runs weighed (MemoryGuard): the total told
    /// when it has moved, and past the limit the largest asked to stop,
    /// then made to. Whether to weigh again (the harness still runs).
    private func guardMemory(of pid: Int32) -> Bool {
        guard endedBecause == nil, let process, process.isRunning, process.processIdentifier == pid else { return false }
        tellKills()
        let tree: ProcessTree
        if let group {
            let kept = ProcessTree.harness(pid, program: HarnessLaunch.program(of: spec.harness)).union([getpid()])
            group.offerFirst(but: kept)
            tree = ProcessTree(group: group, kept: kept)
            if let lower = lowerLimit, tree.memory <= lower { hold(group, to: lower) }
        } else {
            tree = ProcessTree(root: pid)
        }
        let (total, step) = memoryGuard.weigh(tree, root: pid)
        if let total, now.memory != total {
            now.memory = total
            tell(.state(now))
        }
        switch step {
        case .stop(let target, let notice):
            kill(target, SIGTERM)
            log(notice)
            tell(.notice(notice))
        case .kill(let target):
            kill(target, SIGKILL)
        case nil:
            break
        }
        return true
    }

    /// What the kernel ended in the group since the last look, said: which,
    /// and why.
    private func tellKills() {
        guard let group, let kernelKills else { return }
        let count = group.kills
        guard count > killsTold else { return }
        killsTold = count
        let kills = kernelKills.new(), files = group.memory?.files ?? 0
        for kill in kills.isEmpty ? [nil] : kills.map(Optional.some) {
            let notice = memoryGuard.notice(of: kill, files: files)
            log(notice)
            tell(.notice(notice))
        }
    }

    private func hold(_ group: SessionGroup, to bytes: UInt64) {
        lowerLimit = nil
        do { try group.hold(to: bytes) } catch { log("\(error)") }
    }

    /// A new memory limit, in place of its spec's (DriverMessage.memory_limit).
    public func setMemoryLimit(_ bytes: UInt64) {
        memoryGuard.limit = bytes
        if let group {
            // Below what it holds, the kernel would end something at once: the
            // guard asks first, and the kernel holds it once it fits.
            if bytes > 0, let held = group.memory?.total, held > bytes { lowerLimit = bytes } else { hold(group, to: bytes) }
        }
        log("the memory limit is \(bytes == 0 ? "none" : MemoryGuard.gigabytes(bytes)) from now")
    }

    /// The model (and effort) for the turns from now, the conversation
    /// carried on in the harness that runs (DriverMessage.model), never a
    /// restart: Claude is sent a `set_model` control request (ClaudeLine.setModel)
    /// and its model is told once it has answered, or that it was refused and
    /// why (WrapperOutput.modelRefused); Codex takes both on its next
    /// `turn/start`, told at once. Claude is sent the model even when it is the
    /// one last told: another change may still be on its way to it. Claude's effort is a launch option
    /// (`--effort`) it can't change while it runs: only its spec is kept,
    /// for a later launch. An empty model or effort leaves it as it is.
    /// Whether anything was changed.
    @discardableResult
    public func changeModel(_ model: String, effort: String) -> Bool {
        guard endedBecause == nil else { return false }
        var changed = false
        if !effort.isEmpty, effort != self.effort {
            self.effort = effort
            changed = true
        }
        if let lines = client?.change(model: model, effort: effort) {
            write(lines)
            if !model.isEmpty, now.model != model {
                now.model = model
                tell(.state(now))
                changed = true
            }
            log("\(client?.name ?? "The harness")'s model \(model.isEmpty ? "as it was" : model), effort \(effort.isEmpty ? "as it was" : effort), from its next turn")
            return changed
        }
        guard !model.isEmpty else { return changed }
        if echoing {
            guard model != now.model else { return changed }
            now.model = model
            tell(.state(now))
            return true
        }
        guard let input else { return changed }
        let id = "set-model-" + UUID().uuidString.lowercased()
        modelChanges[id] = model
        do {
            try input.write(contentsOf: Data((ClaudeLine.setModel(requestID: id, model: model) + "\n").utf8))
        } catch {
            modelChanges[id] = nil
            log("the model change couldn't be sent: \(error)")
            tell(.modelRefused(model, reason: "It couldn't be sent to Claude."))
            return changed
        }
        return true
    }

    /// control request on its stdin, as Claude Code's SDKs send one
    /// (ClaudeLine.interrupt); it answers it, then ends the turn with its
    /// result. The echo harness's turn just ends, unanswered. Whether there
    /// was a turn to stop.
    @discardableResult
    public func interrupt() -> Bool {
        guard endedBecause == nil, now.busy else {
            log("an interrupt, with no turn under way")
            return false
        }
        if echoing {
            echoTurn = nil
            interrupted = true
            endTurn(error: nil)
            return true
        }
        if let lines = client?.interrupt() {
            // It ends the turn itself, as interrupted.
            interrupted = true
            write(lines)
            return true
        }
        guard let input else { return false }
        let id = "interrupt-" + UUID().uuidString.lowercased()
        interrupts.insert(id)
        interrupted = true
        do {
            try input.write(contentsOf: Data((ClaudeLine.interrupt(requestID: id) + "\n").utf8))
        } catch {
            interrupts.remove(id)
            interrupted = false
            log("the interrupt couldn't be sent: \(error)")
            return false
        }
        return true
    }

    /// Ends the agent: its harness asked to end, and made to.
    public func stop(grace: Duration = .seconds(3)) async {
        if echoing {
            harnessEnded(status: 0, saying: "")
            return
        }
        guard let process, process.isRunning else { return }
        stopping = true
        try? input?.close()
        process.terminate()
        try? await Task.sleep(for: grace)
        if process.isRunning { kill(process.processIdentifier, SIGKILL) }
    }

    /// Ends the agent as `stop` does, and once its harness has ended (its
    /// conversation's files written and closed), runs `returning` with its
    /// session id ("" when the harness never said one) before the end is
    /// told: watchers hear `ended`, and `ended()` answers, only once it
    /// has. For DriverMessage.hand_back, `returning` sends the
    /// conversation up (ConversationReturn). Once only, and nothing once
    /// the agent has ended.
    public func handBack(grace: Duration = .seconds(3), returning: @escaping @Sendable (_ sessionID: String) async -> Void) async {
        guard endedBecause == nil, !awaitingReturn, handingBack == nil else {
            log("a hand-back, with the agent ended or already handing back")
            return
        }
        handingBack = returning
        await stop(grace: grace)
    }

    /// What it has said and is doing, and from now on what changes: taken
    /// together, so nothing falls between them.
    public func attach() -> (rows: [AgentProtocol_V1_TranscriptEntry], state: AgentProtocol_V1_EphemeralState, sessionID: String,
                             ended: String?, changes: AsyncStream<WrapperOutput>) {
        let (stream, continuation) = AsyncStream<WrapperOutput>.makeStream()
        if endedBecause != nil {
            continuation.finish()
        } else {
            let key = UUID()
            watchers[key] = continuation
            continuation.onTermination = { [weak self] _ in Task { await self?.detach(key) } }
        }
        return (rows, now, session, endedBecause, stream)
    }

    /// Why it ended, once it has.
    public func ended() async -> String {
        if let endedBecause { return endedBecause }
        return await withCheckedContinuation { endWaiters.append($0) }
    }

    public var state: AgentProtocol_V1_EphemeralState { now }
    public var sessionID: String { session }
    public var entries: [AgentProtocol_V1_TranscriptEntry] { rows }

    // MARK: - The harness's side

    private func begin(id: String, text: String) {
        codexRun = nil
        codexThought = ""
        var row = AgentProtocol_V1_TranscriptEntry()
        row.id = id
        row.role = .user
        row.text = text
        put(row)
        hadTurn = true
        heard = (Date(), .now)
        now.busy = true
        now.activity = ""
        tell(.state(now))
        if echoing {
            // A moment's work, then the words back and the turn's end.
            echoTurn = id
            Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(200))
                await self?.echo(id: id, text: text)
            }
            return
        }
        if let lines = client?.turn(text) {
            write(lines)
            return
        }
        guard let input else { return }
        try? input.write(contentsOf: Data((ClaudeLine.userTurn(text) + "\n").utf8))
    }

    /// The conversation asked for again, unless the agent has ended meanwhile.
    private func openAgain() {
        guard endedBecause == nil, let lines = client?.openAgain() else { return }
        write(lines)
    }

    /// Lines for the harness's stdin, in order.
    private func write(_ lines: [String]) {
        guard let input else { return }
        for line in lines {
            do {
                try input.write(contentsOf: Data((line + "\n").utf8))
            } catch {
                log("a line couldn't be written to the harness: \(error)")
                return
            }
        }
    }

    /// Says since when the harness has written nothing, once that is
    /// `quietAfter`, while a turn runs and nothing it tells of explains it.
    /// While an approval or a question waits for the person, with or without
    /// a tool under way (a background subagent's), the silence is theirs: it
    /// counts from the answer. False once the harness has ended.
    private func watchQuiet() async -> Bool {
        let asks = await relay?.asks ?? false
        guard endedBecause == nil else { return false }
        if asks { hearsHarness() }
        let quiet = ContinuousClock.now - heard.clock
        if now.busy, now.quietSince == 0, now.tools.isEmpty, now.compactingSince == 0, quiet >= quietAfter {
            log("nothing from the harness for \(quiet.components.seconds) s, with a turn under way")
            now.quietSince = Int64(heard.at.timeIntervalSince1970 * 1000)
            tell(.state(now))
        }
        return true
    }

    /// A line of the harness's, or its wait for the person: not quiet.
    private func hearsHarness() {
        heard = (Date(), .now)
        guard now.quietSince > 0 else { return }
        now.quietSince = 0
        tell(.state(now))
    }

    private func take(_ line: String) {
        hearsHarness()
        if client != nil { return takeClient(line) }
        for event in ClaudeLine.read(line) {
            switch event {
            case .started(let id, let model):
                if id != session {
                    session = id
                    tell(.sessionID(id))
                }
                if hadTurn { ownTurn() }
                changedFrom = nil
                if !model.isEmpty, model != now.model {
                    now.model = model
                    tell(.state(now))
                }
            case .answered(let model):
                answeredBy = model
                guard model != changedFrom else { break }
                changedFrom = nil
                // The init's may carry a mark the message's doesn't ("[1m]").
                guard model != now.model, !now.model.hasPrefix(model + "[") else { break }
                now.model = model
                tell(.state(now))
            case .text(let message, let text):
                ownTurn()
                var row = block(of: message)
                row.text = text
                put(row)
                if !streaming, now.thinking {
                    now.thinking = false
                    tell(.state(now))
                }
            case .thinking(let message, let text):
                if message != nil { ownTurn() }
                if let message {
                    // Its words go on the message's next row.
                    blocks[message, default: 0] += 1
                    if !text.isEmpty { thoughts[message] = thoughts[message].map { $0 + "\n\n" + text } ?? text }
                }
                if !streaming { moved(thinking: true, responding: false) }
            case .blockStarted(let block):
                ownTurn()
                streaming = true
                switch block {
                case .thinking:
                    moved(thinking: true, responding: false)
                case .text:
                    moved(thinking: false, responding: true)
                case .toolUse(let id, let name):
                    // Its row, and its label, come with the whole message.
                    called(id: id, name: name, label: nil)
                }
            case .context(let used):
                guard now.contextUsed != Int64(used) || now.contextCompacted != 0 else { break }
                now.contextUsed = Int64(used)
                now.contextCompacted = 0
                tell(.state(now))
            case .compacting(let on):
                compacting(on)
            case .compacted(let before, let after):
                compacting(false)
                if let after, after > 0 {
                    // Its size now, as Claude Code says it.
                    now.contextUsed = Int64(after)
                    now.contextCompacted = 0
                } else {
                    // The last reading is the context as it was, until
                    // the next request's.
                    now.contextCompacted = before > 0 ? Int64(before) : now.contextUsed
                    now.contextUsed = 0
                }
                tell(.state(now))
            case .toolStarted(let id, let name, let label, let message, let input):
                if message != nil { ownTurn() }
                if let message {
                    var row = block(of: message)
                    row.id = id
                    row.activities = [label]
                    row.toolUse = Self.toolUse(id: id, name: name, input: input)
                    put(row)
                    if name == "Read", let file = JSONText.object(input.json)?["file_path"] as? String {
                        readFiles[id] = (file as NSString).lastPathComponent
                    }
                }
                called(id: id, name: name, label: label)
            case .toolFinished(let id):
                finished.insert(id)
                now.tools.removeAll { $0.id == id }
                tell(.state(now))
            case .toolResult(let output):
                result(output)
            case .turnEnded(let error):
                // A goal met in the turn: its card, from the log, before the end.
                for row in claudeGoals.met(sessionID: session, workingDirectory: spec.workingDirectory) { put(row) }
                endTurn(error: error)
            case .account(let plan, let subscription):
                account(plan: plan, subscription: subscription)
            case .limits(let limits):
                limitsSaid(limits)
            case .spent(let total):
                spentSoFar(total)
            case .background(let tasks):
                guard now.background != tasks else { break }
                now.background = tasks
                tell(.state(now))
            case .controlAnswered(let id, let error, let answer):
                if let side = sideQuestions.removeValue(forKey: id) {
                    sideAnswered(side, answer: error == nil ? answer : nil, failure: error ?? (answer == nil ? "Claude had no answer." : nil))
                    break
                }
                if let model = modelChanges.removeValue(forKey: id) {
                    if let error {
                        log("Claude didn't take the model \(model): \(error)")
                        tell(.modelRefused(model, reason: error))
                    } else if now.model != model {
                        log("Claude's model is \(model) from now")
                        changedFrom = answeredBy
                        now.model = model
                        tell(.state(now))
                    }
                    break
                }
                guard interrupts.remove(id) != nil else { break }
                if let error {
                    interrupted = false
                    log("the harness didn't take the interrupt: \(error)")
                }
            }
        }
    }

    /// A line of a JSON-RPC harness's, as the same rows and states as
    /// Claude's (HarnessClient).
    private func takeClient(_ line: String) {
        guard let (events, lines) = client?.take(line) else { return }
        write(lines)
        for event in events {
            switch event {
            case .session(let id):
                guard id != session else { break }
                session = id
                tell(.sessionID(id))
            case .model(let model):
                guard !model.isEmpty, model != now.model else { break }
                now.model = model
                tell(.state(now))
            case .thinking(let thinking):
                if thinking {
                    moved(thinking: true, responding: false)
                } else if now.thinking {
                    moved(thinking: false, responding: now.responding)
                }
            case .responding:
                moved(thinking: false, responding: true)
            case .message(let id, let text):
                var row = codexRow(id)
                row.text = text
                put(row)
            case .reasoning(let text):
                guard !text.isEmpty else { break }
                codexThought = codexThought.isEmpty ? text : codexThought + "\n\n" + text
            case .toolStarted(let id, let name, let label, let input):
                var row = codexRow(id)
                row.activities = [label]
                row.toolUse = Self.toolUse(id: id, name: name, input: input)
                put(row)
                called(id: id, name: name, label: label)
            case .toolOutput(let output, let files):
                // A picture it looked at (Codex's imageView), by its file.
                var output = output
                for file in files {
                    guard let data = FileManager.default.contents(atPath: file), !data.isEmpty, data.count <= TranscriptDetail.imageLimit
                    else { continue }
                    output.pictures.append(TranscriptDetail.Picture(data: data, mediaType: Self.mediaType(of: file)))
                }
                codexRun = nil
                result(output, name: files.first.map { ($0 as NSString).lastPathComponent })
            case .toolFinished(let id):
                guard now.tools.contains(where: { $0.id == id }) else { break }
                finished.insert(id)
                now.tools.removeAll { $0.id == id }
                tell(.state(now))
            case .subagent(let id, let title, let running):
                if let place = now.subagents.firstIndex(where: { $0.id == id }) {
                    guard now.subagents[place].running != running else { break }
                    now.subagents[place].running = running
                } else {
                    var subagent = AgentProtocol_V1_Subagent()
                    subagent.id = id
                    subagent.title = title
                    subagent.running = running
                    now.subagents.append(subagent)
                }
                tell(.state(now))
            case .turnBegan:
                guard !now.busy else { break }
                now.busy = true
                now.activity = ""
                tell(.state(now))
            case .turnEnded(let error, let wasInterrupted):
                if wasInterrupted { interrupted = true }
                endTurn(error: error)
            case .context(let used, let limit):
                let window = Int64(limit ?? 0)
                guard now.contextUsed != Int64(used) || now.contextCompacted != 0 || (window > 0 && now.contextLimit != window) else { break }
                now.contextUsed = Int64(used)
                if window > 0 { now.contextLimit = window }
                now.contextCompacted = 0
                tell(.state(now))
            case .compacting:
                compacting(true)
            case .compacted:
                compacting(false)
                // Codex says no size after: the last reading is the
                // context as it was, until the next request's.
                guard now.contextUsed > 0 else { break }
                now.contextCompacted = now.contextUsed
                now.contextUsed = 0
                tell(.state(now))
            case .account(let plan, let subscription):
                account(plan: plan, subscription: subscription)
            case .limits(let limits):
                limitsSaid(limits)
            case .sideAnswer(let id, let answer, let failure):
                sideAnswered(id, answer: answer, failure: failure)
            case .spent(let total):
                spentSoFar(total)
            case .approval(let rpcID, let tool, let summary, let inputJSON, let toolUseID):
                ask(rpcID: rpcID, tool: tool, summary: summary, inputJSON: inputJSON, toolUseID: toolUseID)
            case .withdrawn(let rpcID):
                if let id = clientAsks.removeValue(forKey: rpcID) { approvals?.yield(.withdraw(id)) }
            case .notice(let words):
                log(words)
            case .said(let words):
                log(words)
                tell(.notice(words))
            case .ready:
                if !now.busy, !waiting.isEmpty { beginWaiting() }
            case .refusedForNow(let why, let pause):
                if !refusalLogged { log("\(why): asking for it again until it's let go") }
                refusalLogged = true
                Task { [weak self] in
                    try? await Task.sleep(for: pause)
                    await self?.openAgain()
                }
            case .unusable(let why):
                // What waits was never begun: its driver has it still, and gives it to the next agent.
                log(why)
                unusableBecause = why
                Task { [weak self] in await self?.stop() }
            case .goalMet(let objective):
                // The goal's card, met, as Claude's log gives it: a row of its own.
                var row = AgentProtocol_V1_TranscriptEntry()
                row.id = "codex-goal-met-" + UUID().uuidString.lowercased()
                row.role = .tool
                row.toolName = "goal-met"
                row.text = objective
                put(row)
            }
        }
    }

    /// The client's approval, asked of the driver through the relay; declined
    /// when there's none.
    private func ask(rpcID: String, tool: String, summary: String, inputJSON: String, toolUseID: String) {
        guard let approvals else {
            log("\(client?.name ?? "The harness") asked for \(tool) (\(summary)), and with no driver to ask it was declined")
            return answered(rpcID, .deny("This agent has no driver to ask for permission."))
        }
        let id = "ask-" + UUID().uuidString.lowercased()
        clientAsks[rpcID] = id
        let answer: @Sendable (MCPRelay.Decision) -> Void = { [weak self] decision in
            Task { await self?.answered(rpcID, decision, asked: id) }
        }
        approvals.yield(.ask(id: id, tool: tool, summary: summary, inputJSON: inputJSON, toolUseID: toolUseID, answer: answer))
    }

    /// The driver's answer to the approval `rpcID`, to the harness: once, and
    /// only while it still waits on it (as `asked`, when it was asked).
    private func answered(_ rpcID: String, _ decision: MCPRelay.Decision, asked id: String? = nil) {
        if let id {
            guard clientAsks[rpcID] == id else { return }
            clientAsks[rpcID] = nil
        }
        if let lines = client?.answer(rpcID, decision) { write(lines) }
    }

    /// A turn under way that the agent began itself, with nothing sent to
    /// it (Claude Code's own: a command it ran in the background ended, a
    /// goal's next step, a wake-up): busy, as one sent is, so that its
    /// state is told as a turn's and a message sent meanwhile waits for
    /// its end. Nothing for a turn under way already.
    private func ownTurn() {
        hadTurn = true
        guard !now.busy, endedBecause == nil else { return }
        now.busy = true
        now.activity = ""
        tell(.state(now))
    }

    /// Thinking and responding as they are now, told when they changed.
    private func moved(thinking: Bool, responding: Bool) {
        guard now.thinking != thinking || now.responding != responding else { return }
        now.thinking = thinking
        now.responding = responding
        tell(.state(now))
    }

    /// The context being compacted from now, or no longer: told, and
    /// logged with how long it took, since nothing else comes meanwhile.
    private func compacting(_ on: Bool) {
        guard on != (now.compactingSince > 0) else { return }
        let time = Int64(Date().timeIntervalSince1970 * 1000)
        log(on ? "compacting the context" : "compacting ended after \(max(0, time - now.compactingSince) / 1000) s")
        now.compactingSince = on ? time : 0
        tell(.state(now))
    }

    /// A tool's call under way: started once, by its id, whether its block
    /// began or its whole message came first; the whole message's label
    /// (`label`, nil for a block's start, which knows only its name)
    /// replaces the name it began with. One whose result has come isn't
    /// started again.
    private func called(id: String, name: String, label: String?) {
        guard !finished.contains(id) else { return }
        if let place = now.tools.firstIndex(where: { $0.id == id }) {
            guard let label, now.tools[place].label != label else { return }
            now.tools[place].label = label
            if now.activity == now.tools[place].name || now.activity.isEmpty { now.activity = label }
        } else {
            var call = AgentProtocol_V1_ToolCall()
            call.id = id
            call.name = name
            call.label = label ?? name
            now.tools.append(call)
            now.activity = call.label
            if streaming {
                now.thinking = false
                now.responding = false
            }
        }
        tell(.state(now))
    }

    /// The turn's end: free, or on to the next message waiting.
    /// How the account is paid for, told when it changes.
    private func account(plan: String, subscription: Bool) {
        guard now.plan != plan || now.subscription != subscription else { return }
        now.plan = plan
        now.subscription = subscription
        tell(.state(now))
    }

    /// The account's limits as last said, told when they change.
    private func limitsSaid(_ limits: [AgentProtocol_V1_UsageLimit]) {
        guard now.limits != limits else { return }
        now.limits = limits
        tell(.state(now))
    }

    /// The conversation's running total, told when it changes.
    private func spentSoFar(_ total: AgentProtocol_V1_Usage) {
        guard !now.hasSpent || now.spent != total else { return }
        now.spent = total
        tell(.state(now))
    }

    private func endTurn(error: String?) {
        if interrupted {
            log("the turn was interrupted")
        } else if let error {
            log("turn ended in error: \(error)")
            // Said to its user, as the host path says it (a sign-in
            // expired: "Please run /login"), before the state ending it.
            tell(.failure(error))
        }
        compacting(false)
        interrupted = false
        now.busy = false
        now.thinking = false
        now.responding = false
        now.tools = []
        now.activity = ""
        finished = []
        blocks = [:]
        thoughts = [:]
        readFiles = [:]
        codexRun = nil
        codexThought = ""
        // Its end told even when a message waits: the next turn is a turn
        // of its own, which its driver hears begin.
        beginWaiting()
    }

    /// Free: told so, and on to the next message waiting.
    private func beginWaiting() {
        let begins = !waiting.isEmpty && !stopping
        if begins { now.queued = waiting.dropFirst().map(\.text) }
        tell(.state(now))
        if begins {
            let next = waiting.removeFirst()
            begin(id: next.id, text: next.text)
        }
    }

    /// The echo harness's answer to the message `id`.
    private func echo(id: String, text: String) {
        guard endedBecause == nil, echoTurn == id else { return }
        echoTurn = nil
        let reply = #"{"type":"assistant","message":{"id":"echo-\#(id)","content":[{"type":"text","text":\#(Self.json(text))}]}}"#
        take(reply)
        take(#"{"type":"result","subtype":"success","is_error":false}"#)
    }

    /// `text` as a JSON string.
    private static func json(_ text: String) -> String {
        let data = (try? JSONSerialization.data(withJSONObject: ["echo: " + text])) ?? Data("[\"\"]".utf8)
        return String(String(decoding: data, as: UTF8.self).dropFirst().dropLast())
    }

    /// `words`: how it failed (LastWords), where it did.
    private func harnessEnded(status: Int32, saying words: String) {
        guard endedBecause == nil, !awaitingReturn else { return }
        // Ended for memory, perhaps.
        tellKills()
        if let handingBack {
            // A hand-back: the conversation returned first, then the end.
            self.handingBack = nil
            awaitingReturn = true
            let session = self.session
            Task {
                await handingBack(session)
                self.told(status: status, saying: words)
            }
            return
        }
        told(status: status, saying: words)
    }

    /// The harness's end, told: to its watchers and its waiters.
    private func told(status: Int32, saying words: String) {
        guard endedBecause == nil else { return }
        let why = unusableBecause ?? (status == 0 ? "the harness ended" : "the harness ended with status \(status)" + words)
        endedBecause = why
        // The harness's approvals wait no longer.
        for id in clientAsks.values { approvals?.yield(.withdraw(id)) }
        clientAsks = [:]
        approvals?.finish()
        now.busy = false
        now.quietSince = 0
        tell(.state(now))
        tell(.ended(why))
        for continuation in watchers.values { continuation.finish() }
        watchers = [:]
        for waiter in endWaiters { waiter.resume(returning: why) }
        endWaiters = []
    }

    /// The next row of Claude's message `message`: its id by the block's
    /// place, and the thinking before it.
    private func block(of message: String) -> AgentProtocol_V1_TranscriptEntry {
        let place = blocks[message, default: 0]
        blocks[message] = place + 1
        var row = AgentProtocol_V1_TranscriptEntry()
        row.id = "\(message)-\(place)"
        row.role = .assistant
        row.messageID = message
        if let thought = thoughts.removeValue(forKey: message) { row.thinking = TranscriptDetail.thinking(thought) }
        return row
    }

    /// Codex's item `id` as a row of its run, with the reasoning before it.
    private func codexRow(_ id: String) -> AgentProtocol_V1_TranscriptEntry {
        if codexRun == nil { codexRun = id }
        var row = AgentProtocol_V1_TranscriptEntry()
        row.id = id
        row.role = .assistant
        row.messageID = codexRun ?? id
        if !codexThought.isEmpty {
            row.thinking = TranscriptDetail.thinking(codexThought)
            codexThought = ""
        }
        return row
    }

    /// A tool's result as its row, its pictures kept for the driver, named
    /// by the file its call read when it was a Read (or `name`).
    private func result(_ output: TranscriptDetail.Output, name: String? = nil) {
        let named = name ?? readFiles[output.toolUseID] ?? ""
        let row = TranscriptDetail.row(output, name: named)
        for (picture, reference) in zip(output.pictures, row.images) { keep(picture, reference) }
        put(row)
    }

    private static func toolUse(id: String, name: String, input: TranscriptDetail.Input) -> AgentProtocol_V1_ToolUse {
        var call = AgentProtocol_V1_ToolUse()
        call.id = id
        call.name = name
        call.inputJson = input.json
        call.inputShortened = input.shortened
        return call
    }

    /// A picture's type by its file's extension.
    static func mediaType(of file: String) -> String {
        switch (file as NSString).pathExtension.lowercased() {
        case "jpg", "jpeg": "image/jpeg"
        case "gif": "image/gif"
        case "webp": "image/webp"
        default: "image/png"
        }
    }

    /// A picture kept for the connections to come, by its digest and name;
    /// the oldest let go past TranscriptDetail.imagesKept.
    private func keep(_ picture: TranscriptDetail.Picture, _ reference: AgentProtocol_V1_ImageReference) {
        let key = Self.pictureKey(reference)
        guard pictures[key] == nil else { return }
        pictures[key] = (picture, reference)
        pictureOrder.append(key)
        pictureBytes += picture.data.count
        while pictureBytes > TranscriptDetail.imagesKept, pictureOrder.count > 1 {
            let oldest = pictureOrder.removeFirst()
            pictureBytes -= pictures.removeValue(forKey: oldest)?.picture.data.count ?? 0
        }
    }

    static func pictureKey(_ reference: AgentProtocol_V1_ImageReference) -> String {
        reference.digest + "/" + reference.name
    }

    /// A row's picture's pieces, for the driver: none once it has been let
    /// go (the driver has had it).
    public func parts(of reference: AgentProtocol_V1_ImageReference) -> [AgentProtocol_V1_ImagePart] {
        guard let kept = pictures[Self.pictureKey(reference)] else { return [] }
        return TranscriptDetail.parts(kept.picture, reference: kept.reference)
    }

    private func put(_ row: AgentProtocol_V1_TranscriptEntry) {
        if let place = places[row.id] {
            rows[place] = row
        } else {
            places[row.id] = rows.count
            rows.append(row)
        }
        tell(.entry(row))
    }

    private func tell(_ output: WrapperOutput) {
        for continuation in watchers.values { continuation.yield(output) }
    }

    private func detach(_ key: UUID) {
        watchers[key] = nil
    }
}
