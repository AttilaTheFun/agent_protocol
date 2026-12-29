// The codex harness through AgentCore, against FakeCodex playing recorded
// app-server exchanges: the rows and states of a turn, a sign-in failure
// as codex-cli 0.169.0 gave it, approvals and questions there and back,
// an interrupt, a message waiting for its turn, a resume, a compaction.

import AgentProtocol
@testable import AgentWrapper
import XCTest

final class CodexHarnessTests: XCTestCase {
    /// A turn of codex-cli's app server (the lines the wrapper reads, as
    /// Codex 0.169 writes them): reasoning, words, a command and its
    /// output, the context's tokens, more words, the end.
    static let turn: [String] = [
        #"{"method":"turn/started","params":{"threadId":"$THREAD","turn":{"id":"$TURN","items":[],"status":"inProgress","error":null}}}"#,
        #"{"method":"item/started","params":{"threadId":"$THREAD","turnId":"$TURN","item":{"type":"userMessage","id":"u1","content":[{"type":"text","text":"list the files"}]}}}"#,
        #"{"method":"item/started","params":{"threadId":"$THREAD","turnId":"$TURN","item":{"type":"reasoning","id":"r1","summary":[],"content":[]}}}"#,
        #"{"method":"item/reasoning/summaryTextDelta","params":{"threadId":"$THREAD","turnId":"$TURN","itemId":"r1","delta":"Listing"}}"#,
        #"{"method":"item/completed","params":{"threadId":"$THREAD","turnId":"$TURN","item":{"type":"reasoning","id":"r1","summary":["Listing"],"content":[]}}}"#,
        #"{"method":"item/agentMessage/delta","params":{"threadId":"$THREAD","turnId":"$TURN","itemId":"msg_1","delta":"I'll list"}}"#,
        #"{"method":"item/agentMessage/delta","params":{"threadId":"$THREAD","turnId":"$TURN","itemId":"msg_1","delta":" them."}}"#,
        #"{"method":"item/completed","params":{"threadId":"$THREAD","turnId":"$TURN","item":{"type":"agentMessage","id":"msg_1","text":"I'll list them.","phase":"commentary"}}}"#,
        #"{"method":"item/started","params":{"threadId":"$THREAD","turnId":"$TURN","item":{"type":"commandExecution","id":"c1","command":"ls","cwd":"/work","status":"inProgress","commandActions":[]}}}"#,
        #"{"method":"item/commandExecution/outputDelta","params":{"threadId":"$THREAD","turnId":"$TURN","itemId":"c1","delta":"a\nb\n"}}"#,
        #"{"method":"item/completed","params":{"threadId":"$THREAD","turnId":"$TURN","item":{"type":"commandExecution","id":"c1","command":"ls","cwd":"/work","status":"completed","exitCode":0,"aggregatedOutput":"a\nb\n"}}}"#,
        #"{"method":"thread/tokenUsage/updated","params":{"threadId":"$THREAD","turnId":"$TURN","tokenUsage":{"last":{"inputTokens":12000,"cachedInputTokens":9000,"outputTokens":345,"reasoningOutputTokens":40,"totalTokens":12345},"total":{"inputTokens":12000,"cachedInputTokens":9000,"outputTokens":345,"reasoningOutputTokens":40,"totalTokens":12345},"modelContextWindow":272000}}}"#,
        #"{"method":"item/agentMessage/delta","params":{"threadId":"$THREAD","turnId":"$TURN","itemId":"msg_2","delta":"Two files."}}"#,
        #"{"method":"item/completed","params":{"threadId":"$THREAD","turnId":"$TURN","item":{"type":"agentMessage","id":"msg_2","text":"Two files.","phase":"final_answer"}}}"#,
        #"{"method":"turn/completed","params":{"threadId":"$THREAD","turn":{"id":"$TURN","items":[],"status":"completed","error":null}}}"#,
    ]

    /// A turn as codex-cli 0.169.0 gave it signed out (recorded; ids and
    /// URLs trimmed): it retries, says so (`willRetry`), then fails.
    static let signedOut: [String] = [
        #"{"method":"thread/status/changed","params":{"threadId":"$THREAD","status":{"type":"active","activeFlags":[]}},"emittedAtMs":1796006741173}"#,
        #"{"method":"turn/started","params":{"threadId":"$THREAD","turn":{"id":"$TURN","rootTurnId":"$TURN","items":[],"itemsView":"notLoaded","status":"inProgress","error":null,"startedAt":1796006741,"completedAt":null,"durationMs":null}},"emittedAtMs":1796006741173}"#,
        #"{"method":"item/started","params":{"item":{"type":"userMessage","id":"01a22a58-04c0-7382-bbf1-0641eb8d016e","clientId":null,"content":[{"type":"text","text":"hi","text_elements":[]}],"startedAtMs":1796006741185,"completedAtMs":null},"threadId":"$THREAD","turnId":"$TURN","startedAtMs":1796006741185},"emittedAtMs":1796006741185}"#,
        #"{"method":"item/completed","params":{"item":{"type":"userMessage","id":"01a22a58-04c0-7382-bbf1-0641eb8d016e","clientId":null,"content":[{"type":"text","text":"hi","text_elements":[]}],"startedAtMs":1796006741185,"completedAtMs":1796006741185},"threadId":"$THREAD","turnId":"$TURN","contentTokenCount":null,"completedAtMs":1796006741185},"emittedAtMs":1796006741185}"#,
        #"{"method":"error","params":{"error":{"message":"Reconnecting... 2/5","codexErrorInfo":{"responseStreamDisconnected":{"httpStatusCode":401}},"additionalDetails":"unexpected status 401 Unauthorized: Missing bearer or basic authentication in header","misalignment":null},"willRetry":true,"threadId":"$THREAD","turnId":"$TURN"},"emittedAtMs":1796006742000}"#,
        #"{"method":"warning","params":{"threadId":"$THREAD","message":"Falling back from WebSockets to HTTPS transport. unexpected status 401 Unauthorized: Missing bearer or basic authentication in header"},"emittedAtMs":1796006747842}"#,
        #"{"method":"thread/status/changed","params":{"threadId":"$THREAD","status":{"type":"systemError"}},"emittedAtMs":1796006755236}"#,
        #"{"method":"error","params":{"error":{"message":"unexpected status 401 Unauthorized: Missing bearer or basic authentication in header","codexErrorInfo":{"httpConnectionFailed":{"httpStatusCode":401}},"additionalDetails":null,"misalignment":null},"willRetry":false,"threadId":"$THREAD","turnId":"$TURN"},"emittedAtMs":1796006755240}"#,
        #"{"method":"turn/completed","params":{"threadId":"$THREAD","turn":{"id":"$TURN","rootTurnId":"$TURN","items":[],"itemsView":"notLoaded","status":"failed","error":{"message":"unexpected status 401 Unauthorized: Missing bearer or basic authentication in header","codexErrorInfo":{"httpConnectionFailed":{"httpStatusCode":401}},"additionalDetails":null,"misalignment":null},"startedAt":1796006741,"completedAt":1796006755,"durationMs":14083}},"emittedAtMs":1796006755246}"#,
    ]

    /// An agent under FakeCodex playing `turns`, watched from its start.
    struct Run {
        let core: AgentCore
        let watching: AsyncStream<WrapperOutput>
        let log: URL

        /// What the fake was sent, a JSON object a line.
        func sent() throws -> [[String: Any]] {
            let text = (try? String(contentsOf: log, encoding: .utf8)) ?? ""
            return text.split(separator: "\n").compactMap {
                (try? JSONSerialization.jsonObject(with: Data($0.utf8))) as? [String: Any]
            }
        }

        func sent(_ method: String) throws -> [[String: Any]] {
            try sent().filter { $0["method"] as? String == method }
        }
    }

    func run(_ turns: [[String]], resume: String = "", skipPermissions: Bool = false, relay: MCPRelay? = nil,
             account: String? = nil, rateLimits: String? = nil, side: [String]? = nil, refusals: Int = 0) async throws -> Run {
        let recording = try FakeCodex.recording(turns: turns, account: account, rateLimits: rateLimits, side: side, refusals: refusals)
        let log = FileManager.default.temporaryDirectory.appendingPathComponent("fake-codex-\(UUID().uuidString.prefix(8)).log")
        var spec = AgentProtocol_V1_AgentSpec()
        spec.harness = "codex"
        spec.workingDirectory = FileManager.default.temporaryDirectory.path
        spec.resumeSessionID = resume
        spec.skipPermissions = skipPermissions
        spec.effort = "high"
        var agent = AgentProtocol_V1_AgentID()
        agent.uuid = "codex"
        agent.dispatcherURL = "http://dispatcher"
        var launch = try HarnessLaunch.codex(spec, program: FakeCodex.path, contained: false)
        launch.arguments += [recording, log.path]
        let core = AgentCore(agent: agent, spec: spec, launch: launch, approvals: relay)
        let watching = await core.attach().changes
        try await core.start()
        return Run(core: core, watching: watching, log: log)
    }

    /// The states told until the turn under way ends (each change once,
    /// from its start), within `seconds`.
    func states(of run: Run, seconds: Double = 10) async -> [String] {
        let watch = Task {
            var said: [String] = []
            var began = false
            for await output in run.watching {
                guard case .state(let state) = output, began || state.busy else { continue }
                began = true
                let words = PartialMessageTests.said(state)
                if words != said.last { said.append(words) }
                if !state.busy { break }
            }
            return said
        }
        let timeout = Task {
            try await Task.sleep(for: .seconds(seconds))
            watch.cancel()
        }
        let states = await watch.value
        timeout.cancel()
        return states
    }

    static func words(_ rows: [AgentProtocol_V1_TranscriptEntry]) -> [String] {
        rows.map { "\($0.role == .user ? "user" : "agent"): \($0.text.isEmpty ? $0.activities.joined() : $0.text)" }
    }

    func testATurnsRowsAndStates() async throws {
        let run = try await run([Self.turn])
        await run.core.send(id: "m1", text: "list the files")
        let states = await states(of: run)
        XCTAssertEqual(states, ["busy", "thinking", "busy", "responding", "tool Bash: ls", "busy", "responding", "idle"])
        let rows = Self.words(await run.core.entries)
        XCTAssertEqual(rows,
                       ["user: list the files", "agent: I'll list them.", "agent: Bash: ls", "agent: a\nb\n", "agent: Two files."])
        let state = await run.core.state
        XCTAssertEqual(state.model, "gpt-6.1-sol", "the model thread/start says")
        XCTAssertEqual(state.contextUsed, 12345)
        XCTAssertEqual(state.contextLimit, 272_000)
        let session = await run.core.sessionID
        XCTAssertEqual(session, "01a22a57-ed69-7960-ab41-03c605280d5b", "the thread's id")

        // Started as Visor starts it: initialize, then the thread, then the
        // turn with its words, model and effort. The account's reads follow
        // the turn's start, so the turn can end before Codex has read them.
        try await Self.until { (try? run.sent("account/rateLimits/read").isEmpty) == false }
        let methods = try run.sent().compactMap { $0["method"] as? String }
        XCTAssertEqual(Array(methods.filter { !$0.hasPrefix("account/") }.prefix(4)), ["initialize", "initialized", "thread/start", "turn/start"])
        XCTAssertEqual(methods.filter { $0.hasPrefix("account/") }, ["account/read", "account/rateLimits/read"], "the account's reads, once the thread is there")
        let thread = try XCTUnwrap(run.sent("thread/start").first?["params"] as? [String: Any])
        XCTAssertEqual(thread["approvalPolicy"] as? String, "on-request", "it asks before acting")
        XCTAssertEqual(thread["sandbox"] as? String, "workspace-write")
        let turn = try XCTUnwrap(run.sent("turn/start").first?["params"] as? [String: Any])
        XCTAssertEqual(turn["threadId"] as? String, session)
        XCTAssertEqual(turn["effort"] as? String, "high")
        XCTAssertEqual((turn["input"] as? [[String: Any]])?.first?["text"] as? String, "list the files")
        await run.core.stop(grace: .milliseconds(200))
    }

    /// The real thing, signed out: the retries aren't the end, the failure
    /// is, told with Codex's words before the end; no rows but the message.
    func testASignedOutTurnFails() async throws {
        let run = try await run([Self.signedOut])
        await run.core.send(id: "m1", text: "hi")
        let said = await TurnFailureTests.told(run.watching)
        XCTAssertEqual(said, ["busy", "failure: unexpected status 401 Unauthorized: Missing bearer or basic authentication in header", "idle"])
        let rows = Self.words(await run.core.entries)
        XCTAssertEqual(rows, ["user: hi"])
        // Free for the next message.
        let waits = await run.core.send(id: "m2", text: "again")
        XCTAssertFalse(waits)
        await run.core.stop(grace: .milliseconds(200))
    }

    /// A command Codex asks to run goes to the driver as an ApprovalRequest;
    /// its Approval comes back to Codex as the decision.
    func testACommandsApprovalThereAndBack() async throws {
        let relay = MCPRelay(hasDriver: true, asksPermission: false)
        let driver = await relay.driverConnected()
        let run = try await run([[
            #"{"method":"turn/started","params":{"threadId":"$THREAD","turn":{"id":"$TURN","items":[],"status":"inProgress"}}}"#,
            #"{"method":"item/started","params":{"threadId":"$THREAD","turnId":"$TURN","item":{"type":"commandExecution","id":"c1","command":"rm -rf build","cwd":"/work","status":"inProgress"}}}"#,
            #"{"id":0,"method":"item/commandExecution/requestApproval","params":{"threadId":"$THREAD","turnId":"$TURN","itemId":"c1","command":"rm -rf build","cwd":"/work","reason":"outside the sandbox","startedAtMs":1}}"#,
            #"{"method":"serverRequest/resolved","params":{"threadId":"$THREAD","requestId":0}}"#,
            #"{"method":"item/completed","params":{"threadId":"$THREAD","turnId":"$TURN","item":{"type":"commandExecution","id":"c1","command":"rm -rf build","status":"completed","exitCode":0}}}"#,
            #"{"method":"turn/completed","params":{"threadId":"$THREAD","turn":{"id":"$TURN","items":[],"status":"completed","error":null}}}"#,
        ]], relay: relay)
        await run.core.send(id: "m1", text: "clean up")
        let request = try await Self.approval(from: driver)
        XCTAssertEqual(request.tool, "Bash")
        XCTAssertEqual(request.summary, "rm -rf build")
        XCTAssertEqual(request.toolUseID, "c1")
        let input = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(request.inputJson.utf8)) as? [String: Any])
        XCTAssertEqual(input["command"] as? String, "rm -rf build")
        XCTAssertEqual(input["reason"] as? String, "outside the sandbox")
        await relay.take(AgentProtocol_V1_Approval.with { $0.requestID = request.id; $0.allow = true })
        let states = await states(of: run)
        XCTAssertEqual(states.last, "idle")
        let answer = try XCTUnwrap(run.sent().first { $0["id"] as? Int == 0 && $0["method"] == nil })
        XCTAssertEqual((answer["result"] as? [String: Any])?["decision"] as? String, "accept")
        await run.core.stop(grace: .milliseconds(200))
    }

    /// A file change refused: declined, with its files from its item.
    func testAFileChangeRefused() async throws {
        let relay = MCPRelay(hasDriver: true, asksPermission: false)
        let driver = await relay.driverConnected()
        let run = try await run([[
            #"{"method":"turn/started","params":{"threadId":"$THREAD","turn":{"id":"$TURN","items":[],"status":"inProgress"}}}"#,
            #"{"method":"item/started","params":{"threadId":"$THREAD","turnId":"$TURN","item":{"type":"fileChange","id":"f1","status":"inProgress","changes":[{"path":"/work/Sources/A.swift","kind":{"type":"update"},"diff":""},{"path":"/work/README.md","kind":{"type":"add"},"diff":""}]}}}"#,
            #"{"id":"approval-1","method":"item/fileChange/requestApproval","params":{"threadId":"$THREAD","turnId":"$TURN","itemId":"f1","startedAtMs":1}}"#,
            #"{"method":"item/completed","params":{"threadId":"$THREAD","turnId":"$TURN","item":{"type":"fileChange","id":"f1","status":"declined","changes":[]}}}"#,
            #"{"method":"turn/completed","params":{"threadId":"$THREAD","turn":{"id":"$TURN","items":[],"status":"completed","error":null}}}"#,
        ]], relay: relay)
        await run.core.send(id: "m1", text: "edit")
        let request = try await Self.approval(from: driver)
        XCTAssertEqual(request.tool, "Edit")
        XCTAssertEqual(request.summary, "A.swift, README.md")
        let input = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(request.inputJson.utf8)) as? [String: Any])
        XCTAssertEqual(input["file_path"] as? String, "/work/Sources/A.swift")
        await relay.take(AgentProtocol_V1_Approval.with { $0.requestID = request.id; $0.allow = false; $0.reason = "no" })
        _ = await states(of: run)
        let answer = try XCTUnwrap(run.sent().first { $0["id"] as? String == "approval-1" })
        XCTAssertEqual((answer["result"] as? [String: Any])?["decision"] as? String, "decline")
        let rows = Self.words(await run.core.entries)
        XCTAssertEqual(rows, ["user: edit", "agent: Edit: A.swift, README.md"])
        await run.core.stop(grace: .milliseconds(200))
    }

    /// Codex's questions (request_user_input) as AskUserQuestion's, and
    /// the driver's answers back by each question's id.
    func testQuestionsThereAndBack() async throws {
        let relay = MCPRelay(hasDriver: true, asksPermission: false)
        let driver = await relay.driverConnected()
        let run = try await run([[
            #"{"method":"turn/started","params":{"threadId":"$THREAD","turn":{"id":"$TURN","items":[],"status":"inProgress"}}}"#,
            #"{"id":7,"method":"item/tool/requestUserInput","params":{"threadId":"$THREAD","turnId":"$TURN","itemId":"call_1","questions":[{"id":"preferred_color","header":"Color","question":"Which color do you prefer?","isOther":true,"isSecret":false,"options":[{"label":"Red","description":"Choose Red."},{"label":"Blue","description":"Choose Blue."}]}],"isBlocking":false,"autoResolutionMs":null}}"#,
            #"{"method":"turn/completed","params":{"threadId":"$THREAD","turn":{"id":"$TURN","items":[],"status":"completed","error":null}}}"#,
        ]], relay: relay)
        await run.core.send(id: "m1", text: "ask me")
        let request = try await Self.approval(from: driver)
        XCTAssertEqual(request.tool, "AskUserQuestion")
        XCTAssertEqual(request.summary, "Which color do you prefer?")
        var input = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(request.inputJson.utf8)) as? [String: Any])
        let question = try XCTUnwrap((input["questions"] as? [[String: Any]])?.first)
        XCTAssertEqual(question["header"] as? String, "Color")
        XCTAssertEqual((question["options"] as? [[String: Any]])?.map { $0["label"] as? String }, ["Red", "Blue"])
        // As Visor's driver answers an AskUserQuestion: its input, with answers.
        input["answers"] = ["Which color do you prefer?": "Blue"]
        let updated = String(decoding: try JSONSerialization.data(withJSONObject: input), as: UTF8.self)
        await relay.take(AgentProtocol_V1_Approval.with { $0.requestID = request.id; $0.allow = true; $0.updatedInputJson = updated })
        _ = await states(of: run)
        let answer = try XCTUnwrap(run.sent().first { $0["id"] as? Int == 7 && $0["method"] == nil })
        let answers = (answer["result"] as? [String: Any])?["answers"] as? [String: Any]
        XCTAssertEqual((answers?["preferred_color"] as? [String: Any])?["answers"] as? [String], ["Blue"])
        await run.core.stop(grace: .milliseconds(200))
    }

    /// Skipping permissions (every container session, and native ones
    /// started so): Codex runs with approval `never` and its sandbox, and
    /// an approval it asks anyway is declined here, never relayed. Its
    /// questions still go to the driver.
    func testSkippingPermissionsRelaysNoApproval() async throws {
        let relay = MCPRelay(hasDriver: true, asksPermission: false)
        let driver = await relay.driverConnected()
        let run = try await run([[
            #"{"method":"turn/started","params":{"threadId":"$THREAD","turn":{"id":"$TURN","items":[],"status":"inProgress"}}}"#,
            #"{"id":0,"method":"item/commandExecution/requestApproval","params":{"threadId":"$THREAD","turnId":"$TURN","itemId":"c1","command":"rm -rf build","startedAtMs":1}}"#,
            #"{"id":1,"method":"item/tool/requestUserInput","params":{"threadId":"$THREAD","turnId":"$TURN","itemId":"q1","questions":[{"id":"which","header":"Which","question":"Which one?","options":[]}]}}"#,
            #"{"method":"turn/completed","params":{"threadId":"$THREAD","turn":{"id":"$TURN","items":[],"status":"completed","error":null}}}"#,
        ]], skipPermissions: true, relay: relay)
        await run.core.send(id: "m1", text: "go")
        let request = try await Self.approval(from: driver)
        XCTAssertEqual(request.tool, "AskUserQuestion", "the question, not the command, reaches the driver")
        let declined = try XCTUnwrap(run.sent().first { $0["id"] as? Int == 0 && $0["method"] == nil })
        XCTAssertEqual((declined["result"] as? [String: Any])?["decision"] as? String, "decline")
        await relay.take(AgentProtocol_V1_Approval.with { $0.requestID = request.id; $0.allow = false })
        _ = await states(of: run)
        let thread = try XCTUnwrap(run.sent("thread/start").first?["params"] as? [String: Any])
        XCTAssertEqual(thread["approvalPolicy"] as? String, "never")
        XCTAssertEqual(thread["sandbox"] as? String, "workspace-write", "full access only in a container")
        await run.core.stop(grace: .milliseconds(200))
    }

    /// With no driver, an approval is declined at once, not left hanging.
    func testAnApprovalWithNoDriverIsDeclined() async throws {
        let run = try await run([[
            #"{"method":"turn/started","params":{"threadId":"$THREAD","turn":{"id":"$TURN","items":[],"status":"inProgress"}}}"#,
            #"{"id":3,"method":"execCommandApproval","params":{"conversationId":"$THREAD","callId":"call_9","command":["git","push"],"cwd":"/work","parsedCmd":[]}}"#,
            #"{"method":"turn/completed","params":{"threadId":"$THREAD","turn":{"id":"$TURN","items":[],"status":"completed","error":null}}}"#,
        ]], relay: MCPRelay(hasDriver: false, asksPermission: false))
        await run.core.send(id: "m1", text: "push")
        _ = await states(of: run)
        let answer = try XCTUnwrap(run.sent().first { $0["id"] as? Int == 3 && $0["method"] == nil })
        XCTAssertEqual((answer["result"] as? [String: Any])?["decision"] as? String, "denied", "the older protocol's words")
        await run.core.stop(grace: .milliseconds(200))
    }

    /// The driver's interrupt is turn/interrupt for the turn under way; a
    /// message sent meanwhile waits, then begins.
    func testAnInterruptAndAMessageWaiting() async throws {
        let run = try await run([
            [#"{"method":"turn/started","params":{"threadId":"$THREAD","turn":{"id":"$TURN","items":[],"status":"inProgress"}}}"#,
             #"{"method":"item/agentMessage/delta","params":{"threadId":"$THREAD","turnId":"$TURN","itemId":"msg_1","delta":"Working"}}"#,
             #"{"hang":true}"#],
            [#"{"method":"item/completed","params":{"threadId":"$THREAD","turnId":"$TURN","item":{"type":"agentMessage","id":"msg_2","text":"Next."}}}"#,
             #"{"method":"turn/completed","params":{"threadId":"$THREAD","turn":{"id":"$TURN","items":[],"status":"completed","error":null}}}"#],
        ])
        await run.core.send(id: "m1", text: "slow")
        // Under way: responding.
        try await Self.until { await run.core.state.responding }
        let waits = await run.core.send(id: "m2", text: "then this")
        XCTAssertTrue(waits)
        let queued = await run.core.state.queued
        XCTAssertEqual(queued, ["then this"])
        let interrupted = await run.core.interrupt()
        XCTAssertTrue(interrupted)
        try await Self.until { await run.core.entries.count >= 3 }
        try await Self.until { !(await run.core.state.busy) }
        let rows = Self.words(await run.core.entries)
        XCTAssertEqual(rows, ["user: slow", "user: then this", "agent: Next."])
        let interrupt = try XCTUnwrap(run.sent("turn/interrupt").first?["params"] as? [String: Any])
        XCTAssertEqual(interrupt["turnId"] as? String, "turn-1")
        XCTAssertEqual(try run.sent("turn/start").count, 2)
        await run.core.stop(grace: .milliseconds(200))
    }

    /// A resumed session: thread/resume by its id, which is the session's
    /// at once.
    func testAResume() async throws {
        let run = try await run([Self.turn], resume: "thread-before")
        let session = await run.core.sessionID
        XCTAssertEqual(session, "thread-before")
        await run.core.send(id: "m1", text: "go on")
        _ = await states(of: run)
        let resume = try XCTUnwrap(run.sent("thread/resume").first?["params"] as? [String: Any])
        XCTAssertEqual(resume["threadId"] as? String, "thread-before")
        XCTAssertEqual(resume["excludeTurns"] as? Bool, true, "a long thread's turns would hold up all that comes after")
        XCTAssertTrue(try run.sent("thread/start").isEmpty)
        XCTAssertEqual((try run.sent("turn/start").first?["params"] as? [String: Any])?["threadId"] as? String, "thread-before")
        await run.core.stop(grace: .milliseconds(200))
    }

    /// The thread refused, as the Codex before it hasn't ended yet: asked
    /// for again until it's given, what was sent meanwhile waiting, not
    /// begun and lost.
    func testARefusedThreadIsAskedForAgain() async throws {
        let run = try await run([Self.turn], resume: "thread-before", refusals: 2)
        let waits = await run.core.send(id: "m1", text: "go on")
        XCTAssertTrue(waits)
        let state = await run.core.state
        XCTAssertFalse(state.busy, "no turn yet")
        XCTAssertEqual(state.queued, ["go on"])
        try await Self.until { (try? run.sent("turn/start").count) == 1 }
        _ = await states(of: run)
        XCTAssertEqual(try run.sent("thread/resume").count, 3)
        XCTAssertEqual(try run.sent("turn/start").count, 1, "once")
        let queued = await run.core.state.queued
        XCTAssertEqual(queued, [])
        await run.core.stop(grace: .milliseconds(200))
    }

    /// One refused for good ends the agent, saying why: what was sent never
    /// began, so its driver gives it to the next.
    func testAThreadRefusedForGoodEndsTheAgent() async throws {
        var client = CodexClient(settings: .init(folder: "/w", approvalPolicy: "never", sandbox: "read-only", model: "", effort: ""))
        _ = client.open(resume: "t-1")
        func refusal(_ id: Int, _ why: String) -> String { #"{"id":\#(id),"error":{"code":-32603,"message":"\#(why)"}}"# }
        for id in 0..<(CodexClient.refusalsAllowed - 1) {
            let (events, lines) = client.take(refusal(2 + id, "thread t-1 already has an active writer"))
            guard case .refusedForNow? = events.first, lines.isEmpty else { return XCTFail("\(id): \(events)") }
            XCTAssertFalse(client.isReady)
            XCTAssertEqual(client.openAgain().count, 1)
        }
        let last = client.take(refusal(1 + CodexClient.refusalsAllowed, "thread t-1 already has an active writer")).events
        XCTAssertEqual(last, [.unusable("Codex could not resume the thread: thread t-1 already has an active writer")])

        var gone = CodexClient(settings: client.settings)
        _ = gone.open(resume: "t-2")
        XCTAssertEqual(gone.take(refusal(2, "no rollout found")).events, [.unusable("Codex could not resume the thread: no rollout found")])

        let run = try await run([Self.turn], resume: "thread-gone", refusals: -1)
        await run.core.send(id: "m1", text: "go on")
        let why = await run.core.ended()
        XCTAssertEqual(why, "Codex could not resume the thread: no rollout found")
        XCTAssertTrue(try run.sent("turn/start").isEmpty)
        let rows = await run.core.entries
        XCTAssertTrue(rows.isEmpty, "never begun")
    }

    /// `/compact` is Codex's request, no turn and no row; once compacted,
    /// the context is as it was until the next request's.
    func testCompactIsARequest() async throws {
        let run = try await run([Self.turn])
        await run.core.send(id: "m1", text: "list the files")
        _ = await states(of: run)
        let waits = await run.core.send(id: "m2", text: "/compact")
        XCTAssertFalse(waits)
        try await Self.until { await run.core.state.contextCompacted != 0 }
        let state = await run.core.state
        XCTAssertEqual(state.contextCompacted, 12345)
        XCTAssertEqual(state.contextUsed, 0)
        XCTAssertFalse(state.busy)
        XCTAssertEqual(try run.sent("thread/compact/start").count, 1)
        let rows = Self.words(await run.core.entries)
        XCTAssertEqual(rows.count, 5, "no row for the command")
        await run.core.stop(grace: .milliseconds(200))
    }

    /// A subagent's words are its own: they don't make the session
    /// respond; its start and end are the session's subagents.
    func testASubagentsLinesAreItsOwn() async throws {
        let run = try await run([[
            #"{"method":"turn/started","params":{"threadId":"$THREAD","turn":{"id":"$TURN","items":[],"status":"inProgress"}}}"#,
            #"{"method":"item/started","params":{"threadId":"$THREAD","item":{"type":"subAgentActivity","id":"call_1","kind":"started","agentThreadId":"sub","agentPath":"/root/arithmetic"}}}"#,
            #"{"method":"item/agentMessage/delta","params":{"threadId":"sub","itemId":"s1","delta":"4"}}"#,
            #"{"method":"item/completed","params":{"threadId":"sub","item":{"type":"agentMessage","id":"s1","text":"4"}}}"#,
            #"{"method":"item/started","params":{"threadId":"$THREAD","item":{"type":"subAgentActivity","id":"call_2","kind":"completed","agentThreadId":"sub","agentPath":"/root/arithmetic"}}}"#,
            #"{"method":"turn/completed","params":{"threadId":"sub","turn":{"id":"sub-turn","items":[],"status":"completed","error":null}}}"#,
            #"{"method":"turn/completed","params":{"threadId":"$THREAD","turn":{"id":"$TURN","items":[],"status":"completed","error":null}}}"#,
        ]])
        await run.core.send(id: "m1", text: "add")
        let states = await states(of: run)
        XCTAssertEqual(states, ["busy", "tool Agent: arithmetic", "idle"], "the subagent's turn's end isn't the session's")
        let rows = Self.words(await run.core.entries)
        XCTAssertEqual(rows, ["user: add", "agent: Agent: arithmetic"])
        let subagents = await run.core.state.subagents
        XCTAssertEqual(subagents.map(\.title), ["arithmetic"])
        XCTAssertEqual(subagents.map(\.running), [false])
        await run.core.stop(grace: .milliseconds(200))
    }

    /// Waits (up to 5 s) for `condition`.
    static func until(_ condition: () async -> Bool) async throws {
        for _ in 0..<100 {
            if await condition() { return }
            try await Task.sleep(for: .milliseconds(50))
        }
    }

    /// The next ApprovalRequest the driver is sent.
    static func approval(from driver: AsyncStream<AgentProtocol_V1_WrapperMessage>) async throws -> AgentProtocol_V1_ApprovalRequest {
        let wait = Task { () -> AgentProtocol_V1_ApprovalRequest? in
            for await message in driver {
                if case .approval(let request) = message.message { return request }
            }
            return nil
        }
        let timeout = Task {
            try await Task.sleep(for: .seconds(10))
            wait.cancel()
        }
        defer { timeout.cancel() }
        let request = await wait.value
        return try XCTUnwrap(request, "no approval came")
    }

    /// Codex's items, recorded from codex-cli's app server: its reasoning
    /// on the next row, a command's output, an MCP tool's words and
    /// picture, a picture it looked at, each row of a run under its first
    /// item's id.
    func testCodexsRowsCarryTheirDetail() async throws {
        let shot = FileManager.default.temporaryDirectory.appendingPathComponent("codex-shot-\(UUID().uuidString.prefix(6)).png")
        try XCTUnwrap(Data(base64Encoded: TranscriptDetailTests.png)).write(to: shot)
        defer { try? FileManager.default.removeItem(at: shot) }
        let turn = [
            #"{"method":"turn/started","params":{"threadId":"$THREAD","turn":{"id":"$TURN","items":[],"status":"inProgress","error":null}}}"#,
            #"{"method":"item/started","params":{"threadId":"$THREAD","turnId":"$TURN","item":{"type":"reasoning","id":"r1","summary":[],"content":[]}}}"#,
            #"{"method":"item/completed","params":{"threadId":"$THREAD","turnId":"$TURN","item":{"type":"reasoning","id":"r1","summary":["**Listing**","The files first."],"content":[]}}}"#,
            #"{"method":"item/completed","params":{"threadId":"$THREAD","turnId":"$TURN","item":{"type":"agentMessage","id":"msg_1","text":"I'll list them.","phase":"commentary"}}}"#,
            #"{"method":"item/started","params":{"threadId":"$THREAD","turnId":"$TURN","item":{"type":"commandExecution","id":"c1","command":"ls","cwd":"/work","status":"inProgress","commandActions":[]}}}"#,
            #"{"method":"item/completed","params":{"threadId":"$THREAD","turnId":"$TURN","item":{"type":"commandExecution","id":"c1","command":"ls","cwd":"/work","status":"failed","exitCode":2,"aggregatedOutput":"ls: no such file\n"}}}"#,
            #"{"method":"item/started","params":{"threadId":"$THREAD","turnId":"$TURN","item":{"type":"mcpToolCall","id":"m1","server":"nimbus","tool":"screenshot","status":"inProgress","arguments":{"id":"vm-1"}}}}"#,
            #"{"method":"item/completed","params":{"threadId":"$THREAD","turnId":"$TURN","item":{"type":"mcpToolCall","id":"m1","server":"nimbus","tool":"screenshot","status":"completed","arguments":{"id":"vm-1"},"result":{"content":[{"type":"text","text":"Taken."},{"type":"image","data":"\#(TranscriptDetailTests.png)","mimeType":"image/png"}]}}}}"#,
            #"{"method":"item/started","params":{"threadId":"$THREAD","turnId":"$TURN","item":{"type":"imageView","id":"v1","path":"\#(shot.path)"}}}"#,
            #"{"method":"item/completed","params":{"threadId":"$THREAD","turnId":"$TURN","item":{"type":"imageView","id":"v1","path":"\#(shot.path)"}}}"#,
            #"{"method":"item/completed","params":{"threadId":"$THREAD","turnId":"$TURN","item":{"type":"agentMessage","id":"msg_2","text":"Done.","phase":"final_answer"}}}"#,
            #"{"method":"turn/completed","params":{"threadId":"$THREAD","turn":{"id":"$TURN","items":[],"status":"completed","error":null}}}"#,
        ]
        let run = try await run([turn])
        await run.core.send(id: "q1", text: "list the files")
        _ = await states(of: run)
        let rows = await run.core.entries
        await run.core.stop(grace: .milliseconds(200))
        XCTAssertEqual(rows.map(\.id), ["q1", "msg_1", "c1", "result-c1", "m1", "result-m1", "v1", "result-v1", "msg_2"])
        XCTAssertEqual(rows.map(\.messageID), ["", "msg_1", "msg_1", "", "m1", "", "v1", "", "msg_2"],
                       "a run of items until a result: one message")
        XCTAssertEqual(rows[1].thinking, "**Listing**\n\nThe files first.", "its reasoning, on the next row")
        XCTAssertEqual(rows[2].toolUse.inputJson, #"{"command":"ls","cwd":"/work"}"#)
        XCTAssertEqual(rows[3].toolResult.text, "ls: no such file\n")
        XCTAssertTrue(rows[3].toolResult.isError, "it failed")
        XCTAssertEqual(rows[4].toolUse.name, "screenshot")
        XCTAssertEqual(rows[4].toolUse.inputJson, #"{"id":"vm-1"}"#)
        XCTAssertEqual(rows[5].text, "Taken.")
        XCTAssertEqual(rows[5].images.map(\.digest), [TranscriptDetailTests.pngDigest])
        XCTAssertEqual(rows[6].activities, ["View image: \(shot.lastPathComponent)"])
        XCTAssertEqual(rows[7].images.map(\.digest), [TranscriptDetailTests.pngDigest], "the file's bytes")
        XCTAssertEqual(rows[7].images.map(\.name), [shot.lastPathComponent])
        let parts = await run.core.parts(of: rows[7].images[0])
        XCTAssertEqual(parts.first?.data, Data(base64Encoded: TranscriptDetailTests.png))
    }
}
