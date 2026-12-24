// pi through AgentCore, against FakePi playing scripted rpc exchanges: a
// turn's rows and states, the work between `agent_end` and `agent_settled`, a
// `handled` prompt, one pi refuses, a side question answered with why, an
// interrupt that cancels a dialog and then aborts, one whose run settles inside
// the grace, a live model change, a resumed session, the MCP extension, and an
// interrupt whose run never settles.
//
// The states are read once the harness has ended, from what `attach` told in
// order: the stream buffers them, and a turn is over when the core says it is
// idle (waited for, not read from a second Task).

import AgentProtocol
@testable import AgentWrapper
import Foundation
import Synchronization
import XCTest

final class PiCoreTests: XCTestCase {
    /// An agent under FakePi playing `script`, watched from its start.
    struct Run {
        let core: AgentCore
        let launch: HarnessLaunch
        let watching: AsyncStream<WrapperOutput>
        let log: URL

        /// What the fake was sent, a JSON object a line.
        func sent() throws -> [[String: Any]] {
            text().split(separator: "\n").compactMap {
                (try? JSONSerialization.jsonObject(with: Data($0.utf8))) as? [String: Any]
            }
        }

        func types() throws -> [String] { try sent().compactMap { $0["type"] as? String } }

        func text() -> String { (try? String(contentsOf: log, encoding: .utf8)) ?? "" }
    }

    func run(_ script: String, resume: String = "", model: String = "", effort: String = "",
             mcp: HarnessLaunch.MCP? = nil, grace: Duration = .seconds(20),
             skipPermissions: Bool = false, attachFirst: Bool = true,
             relay: MCPRelay? = nil) async throws -> Run {
        let log = FileManager.default.temporaryDirectory.appendingPathComponent("fake-pi-core-\(UUID().uuidString.prefix(8)).log")
        var spec = AgentProtocol_V1_AgentSpec()
        spec.harness = "pi"
        spec.workingDirectory = FileManager.default.temporaryDirectory.path
        spec.resumeSessionID = resume
        spec.model = model
        spec.effort = effort
        spec.skipPermissions = skipPermissions
        var agent = AgentProtocol_V1_AgentID()
        agent.uuid = "pi"
        agent.dispatcherURL = "http://dispatcher"
        var launch = try HarnessLaunch.for(spec, piProgram: FakePi.path, mcp: mcp)
        launch.arguments += [script, log.path]
        let core = AgentCore(agent: agent, spec: spec, launch: launch, approvals: relay, piInterruptGrace: grace)
        if !attachFirst {
            try await core.start()
            let watching = await core.attach().changes
            return Run(core: core, launch: launch, watching: watching, log: log)
        }
        let watching = await core.attach().changes
        try await core.start()
        return Run(core: core, launch: launch, watching: watching, log: log)
    }

    /// The MCP server a gated run is launched with: enough for the extension
    /// to be written (`VISOR_APPROVALS` is the launch's, not this one's).
    static let gate = HarnessLaunch.MCP(command: "/opt/wrapper/agent-wrapper", socket: "/tmp/agent-mcp-gate/mcp.sock")

    /// What a driver heard, as it hears it: one task collecting, because a
    /// stream is read once, and a test looks at it more than once.
    final class Driver: @unchecked Sendable {
        private let heard = Mutex<[AgentProtocol_V1_WrapperMessage]>([])
        private var task: Task<Void, Never>?
        init(_ messages: AsyncStream<AgentProtocol_V1_WrapperMessage>) {
            task = Task { [weak self] in
                for await message in messages {
                    guard let self else { return }
                    heard.withLock { $0.append(message) }
                }
            }
        }
        func stop() { task?.cancel() }
        var messages: [AgentProtocol_V1_WrapperMessage] { heard.withLock { $0 } }
        var approval: AgentProtocol_V1_ApprovalRequest? {
            messages.lazy.compactMap { message in
                if case .approval(let request) = message.message { return request }
                return nil
            }.first
        }
        var withdrawn: [String] {
            messages.compactMap { message in
                if case .approvalWithdrawn(let id) = message.message { return id }
                return nil
            }
        }
    }

    /// Waits until `condition` holds, or `seconds` pass: whether it does.
    @discardableResult
    func wait(_ seconds: Double = 5, until condition: () async -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            if await condition() { return true }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return await condition()
    }

    /// A state as a word for what it is doing: `Said`'s reading, kept here so
    /// the tests that read it say so the same way.
    static func said(_ state: AgentProtocol_V1_EphemeralState) -> String { Said.said(state) }

    static func words(_ rows: [AgentProtocol_V1_TranscriptEntry]) -> [String] {
        rows.map { "\($0.role == .user ? "user" : "agent"): \($0.text.isEmpty ? $0.activities.joined() : $0.text)" }
    }

    /// The states `changes` told, each change once, from the first busy: read
    /// once the harness has ended, so the stream finishes.
    static func states(_ changes: AsyncStream<WrapperOutput>) async -> [String] {
        var said: [String] = []
        var began = false
        for await output in changes {
            guard case .state(let state) = output, began || state.busy else { continue }
            began = true
            let words = Self.said(state)
            if words != said.last { said.append(words) }
        }
        return said
    }

    /// Every output `changes` told, read once the harness has ended (the stream
    /// finishes then), in order.
    static func heard(_ changes: AsyncStream<WrapperOutput>) async -> [WrapperOutput] {
        var told: [WrapperOutput] = []
        for await output in changes { told.append(output) }
        return told
    }

    /// The notices `changes` told, in order.
    static func notices(_ changes: AsyncStream<WrapperOutput>) async -> [String] {
        var said: [String] = []
        for output in await heard(changes) {
            if case .notice(let words) = output { said.append(words) }
        }
        return said
    }

    /// The reasons a turn ended in error that `changes` told, in order.
    static func failures(_ changes: AsyncStream<WrapperOutput>) async -> [String] {
        var said: [String] = []
        for output in await heard(changes) {
            if case .failure(let why) = output { said.append(why) }
        }
        return said
    }

    /// The side answers `changes` told, in order.
    static func answers(_ changes: AsyncStream<WrapperOutput>) async -> [AgentProtocol_V1_SideAnswer] {
        var said: [AgentProtocol_V1_SideAnswer] = []
        for output in await heard(changes) {
            if case .sideAnswer(let answer) = output { said.append(answer) }
        }
        return said
    }

    static func question(_ id: String, _ words: String) -> AgentProtocol_V1_SideQuestion {
        .with { asked in
            asked.id = id
            asked.question = words
        }
    }

    /// A turn with a thought, its words, a tool and its output, the context's
    /// tokens and what they cost, then a follow-up after `agent_end` that is
    /// still the same turn.
    func testATurnsRowsAndStates() async throws {
        let script = try FakePi.script(onPrompt: [
            #"{"type":"agent_start"}"#,
            #"{"type":"message_update","assistantMessageEvent":{"type":"thinking_start","contentIndex":0}}"#,
            #"{"type":"message_update","assistantMessageEvent":{"type":"text_delta","contentIndex":0,"delta":"I'll list"}}"#,
            #"{"type":"message_update","assistantMessageEvent":{"type":"text_delta","contentIndex":0,"delta":" them."}}"#,
            #"{"type":"tool_execution_start","toolCallId":"c1","toolName":"bash","args":{"command":"ls"}}"#,
            #"{"type":"tool_execution_end","toolCallId":"c1","toolName":"bash","result":{"content":[{"type":"text","text":"a\nb"}]},"isError":false}"#,
            #"{"type":"message_end","message":{"role":"assistant","provider":"anthropic","model":"claude-sonnet-4-20250514","usage":{"input":1000,"output":50,"cacheRead":200,"cacheWrite":0,"totalTokens":1250,"cost":{"total":0.01}}}}"#,
            #"{"type":"agent_end","messages":[],"willRetry":false}"#,
            #"{"type":"message_update","assistantMessageEvent":{"type":"text_delta","contentIndex":0,"delta":" and more"}}"#,
            #"{"type":"agent_settled","aborted":false}"#,
        ])
        let run = try await run(script)
        await run.core.send(id: "m1", text: "list the files")
        let idle = await wait { await !run.core.state.busy }
        XCTAssertTrue(idle, "agent_settled is the turn's end")
        let rows = await run.core.entries
        XCTAssertEqual(Self.words(rows), ["user: list the files", "agent: I'll list them.", "agent: bash: ls", "agent: a\nb",
                                          "agent:  and more"],
                       "the deltas are one row, the tool and its output their own, and the follow-up a new one")
        let state = await run.core.state
        XCTAssertEqual(state.model, "anthropic/claude-sonnet-4-20250514", "the model get_state names")
        XCTAssertEqual(state.contextUsed, 1250, "the assistant message's tokens")
        XCTAssertEqual(state.contextLimit, 200_000, "the window get_state names")
        XCTAssertTrue(state.hasSpent, "the message's usage is a session's spend")
        XCTAssertEqual(state.spent.input, 1200, "the input, its cache reads counted as sent")
        XCTAssertEqual(state.spent.cached, 200)
        XCTAssertEqual(state.spent.output, 50)
        XCTAssertEqual(state.spent.cost, 0.01)
        let session = await run.core.sessionID
        XCTAssertNotNil(UUID(uuidString: session), "the session is the id the launch named, which get_state said")
        await run.core.stop(grace: .milliseconds(200))
        let told = await Self.states(run.watching)
        XCTAssertEqual(told, ["busy", "thinking", "responding", "tool bash: ls", "busy", "responding", "idle"],
                       "work after agent_end is still the turn's, and only the settle ends it")
    }

    /// A prompt pi took as one of its own commands begins no run, so the turn
    /// ends there rather than waiting for a settle that can't come.
    func testAHandledPromptEndsTheTurn() async throws {
        let run = try await run(try FakePi.script(disposition: "handled"))
        await run.core.send(id: "m1", text: "/mycommand")
        let idle = await wait { await !run.core.state.busy }
        XCTAssertTrue(idle, "no run began, so nothing waits for a settle")
        let rows = await run.core.entries
        XCTAssertEqual(Self.words(rows), ["user: /mycommand"])
        let waits = await run.core.send(id: "m2", text: "next")
        XCTAssertFalse(waits, "the session is free for the next message")
        let again = await wait { await !run.core.state.busy }
        XCTAssertTrue(again)
        await run.core.stop(grace: .milliseconds(200))
        let told = await Self.states(run.watching)
        XCTAssertEqual(told, ["busy", "idle", "busy", "idle"], "each of the two turns ended where it began")
    }

    /// An interrupt answers the dialog holding `abort` off, then aborts, and
    /// the settle pi sends is the turn's end.
    func testAnInterruptCancelsTheDialogThenAborts() async throws {
        let script = try FakePi.script(onPrompt: [
            #"{"type":"agent_start"}"#,
            #"{"type":"extension_ui_request","id":"d1","method":"confirm","title":"Allow?"}"#,
            #"{"type":"message_update","assistantMessageEvent":{"type":"text_delta","contentIndex":0,"delta":"working"}}"#,
        ], onAbort: [#"{"type":"agent_settled","aborted":true}"#])
        let run = try await run(script)
        await run.core.send(id: "m1", text: "go")
        let heard = await wait { run.text().contains("extension_ui_response") }
        XCTAssertTrue(heard, "the dialog is answered as it arrives")
        let stopped = await run.core.interrupt()
        XCTAssertTrue(stopped)
        let idle = await wait { await !run.core.state.busy }
        XCTAssertTrue(idle, "the abort's settle is the turn's end")
        let types = try run.types()
        XCTAssertEqual(types, ["get_state", "prompt", "extension_ui_response", "abort"],
                       "the dialog first, so `abort` isn't held off")
        let answered = try XCTUnwrap(run.sent().first { $0["type"] as? String == "extension_ui_response" })
        XCTAssertEqual(answered["cancelled"] as? Bool, true, "nobody here can answer it")
        await run.core.stop(grace: .milliseconds(200))
        let told = await Self.states(run.watching)
        XCTAssertEqual(told.last, "idle")
    }

    /// The model and the effort change live, and the level reported is the one
    /// the model took, not the one asked for.
    func testAModelChangeIsLiveAndTheLevelIsPis() async throws {
        let run = try await run(try FakePi.script(clampsTo: "low"))
        let changed = await run.core.changeModel("z-ai/glm-5", effort: "max")
        XCTAssertTrue(changed)
        let took = await wait { await run.core.state.model == "z-ai/glm-5" }
        XCTAssertTrue(took, "pi's answer is the model it now runs")
        let level = await wait { await run.core.effort == "low" }
        XCTAssertTrue(level, "the level pi clamped to, not the one asked for")
        let state = await run.core.state
        XCTAssertEqual(state.contextLimit, 200_000, "the new model's window")
        let types = try run.types()
        XCTAssertEqual(types, ["get_state", "set_model", "set_thinking_level"])
        let model = try XCTUnwrap(run.sent().first { $0["type"] as? String == "set_model" })
        XCTAssertEqual(model["provider"] as? String, "z-ai", "the provider and the id apart")
        XCTAssertEqual(model["modelId"] as? String, "glm-5")
        await run.core.stop(grace: .milliseconds(200))
    }

    /// A resumed session is the one it was: pi opens it by its id, and says so.
    func testAResumedSessionIsTheOneItWas() async throws {
        let run = try await run(try FakePi.script(onPrompt: [#"{"type":"agent_start"}"#, #"{"type":"agent_settled","aborted":false}"#]),
                                resume: "s1")
        _ = await wait { await run.core.sessionID == "s1" }
        let session = await run.core.sessionID
        XCTAssertEqual(session, "s1", "launch: \(run.launch.arguments); log: \(run.text())")
        await run.core.send(id: "m1", text: "carry on")
        let idle = await wait { await !run.core.state.busy }
        XCTAssertTrue(idle)
        let rows = await run.core.entries
        XCTAssertEqual(Self.words(rows).first, "user: carry on")
        await run.core.stop(grace: .milliseconds(200))
    }

    /// A restarted wrapper's rows are its own: Visor keeps a session's rows by
    /// id across an agent restart, so a second process's `pi-1` would replace
    /// the first process's row instead of adding the second answer after its
    /// question (the pair run's lost reply).
    func testASecondWrapperDoesNotReuseTheFirstsRowIDs() async throws {
        let script = try FakePi.script(onPrompt: [
            #"{"type":"agent_start"}"#,
            #"{"type":"message_update","assistantMessageEvent":{"type":"text_delta","contentIndex":0,"delta":"ready"}}"#,
            #"{"type":"agent_settled","aborted":false}"#,
        ])
        let first = try await run(script, resume: "s1")
        await first.core.send(id: "m1", text: "ready")
        let firstIdle = await wait { await !first.core.state.busy }
        XCTAssertTrue(firstIdle)
        let firstRows = await first.core.entries
        await first.core.stop(grace: .milliseconds(200))

        // The same session, a second wrapper process: its first turn answers
        // the same words, and its rows must not take the first's ids.
        let second = try await run(script, resume: "s1")
        await second.core.send(id: "m2", text: "ready")
        let secondIdle = await wait { await !second.core.state.busy }
        XCTAssertTrue(secondIdle)
        let secondRows = await second.core.entries
        await second.core.stop(grace: .milliseconds(200))

        let firstIDs = firstRows.map(\.id)
        let secondIDs = secondRows.map(\.id)
        XCTAssertEqual(secondRows.map(\.role), [.user, .assistant], "the second wrapper's turn is its own two rows")
        XCTAssertFalse(firstIDs.contains(secondIDs[1]),
                       "the second wrapper's first assistant row id \(secondIDs[1]) is one the first used (\(firstIDs))")
        XCTAssertTrue(Set(firstIDs).isDisjoint(with: Set(secondIDs)),
                      "nothing the second wrapper wrote reuses an id the first did: \(firstIDs) vs \(secondIDs)")
    }

    /// The MCP server goes to pi as the extension `-e` loads, and a turn runs
    /// under a launch that carries it.
    func testTheMCPExtensionIsPassedAndTheTurnRuns() async throws {
        let mcp = HarnessLaunch.MCP(command: "/opt/wrapper/agent-wrapper", socket: "/tmp/agent-mcp-x/mcp.sock")
        defer { HarnessLaunch.removePiExtension() }
        let run = try await run(try FakePi.script(onPrompt: [
            #"{"type":"agent_start"}"#,
            #"{"type":"message_update","assistantMessageEvent":{"type":"text_delta","contentIndex":0,"delta":"hi"}}"#,
            #"{"type":"agent_settled","aborted":false}"#,
        ]), mcp: mcp)
        let es = run.launch.arguments.indices.filter { run.launch.arguments[$0] == "-e" }
        XCTAssertEqual(es.count, 2, "builtin:mcp, then the extension")
        XCTAssertEqual(run.launch.arguments[es[0] + 1], "builtin:mcp")
        let file = run.launch.arguments[es[1] + 1]
        XCTAssertTrue(FileManager.default.fileExists(atPath: file))
        XCTAssertEqual(run.launch.environment["AGENT_MCP_SOCKET"], mcp.socket, "the server reaches the wrapper's socket")
        await run.core.send(id: "m1", text: "hello")
        let idle = await wait { await !run.core.state.busy }
        XCTAssertTrue(idle, "a turn runs under the launch that carries the extension")
        await run.core.stop(grace: .milliseconds(200))
        let told = await Self.states(run.watching)
        XCTAssertEqual(told, ["busy", "responding", "idle"])
    }

    /// The session's spend is the sum of its requests, cache writes included:
    /// `added` is the whole point of takePi's `.spent` and no test had two.
    func testTwoMessagesSpendIsTheSessionsSum() async throws {
        let script = try FakePi.script(onPrompt: [
            #"{"type":"agent_start"}"#,
            #"{"type":"message_end","message":{"role":"assistant","usage":{"input":100,"output":10,"cacheRead":20,"cacheWrite":30,"totalTokens":160,"cost":{"total":0.01}}}}"#,
            #"{"type":"message_end","message":{"role":"assistant","usage":{"input":200,"output":40,"cacheRead":5,"cacheWrite":7,"totalTokens":252,"cost":{"total":0.02}}}}"#,
            #"{"type":"agent_settled","aborted":false}"#,
        ])
        let run = try await run(script)
        await run.core.send(id: "m1", text: "go")
        let idle = await wait { await !run.core.state.busy }
        XCTAssertTrue(idle)
        let state = await run.core.state
        XCTAssertEqual(state.spent.input, 362, "both requests' input: 100+20+30 and 200+5+7")
        XCTAssertEqual(state.spent.cached, 25)
        XCTAssertEqual(state.spent.output, 50)
        XCTAssertEqual(state.spent.cost, 0.03, accuracy: 0.0001)
        await run.core.stop(grace: .milliseconds(200))
    }

    /// A second turn's rows are its own: `begin` resets the row, and the
    /// counter must not reset with it, or the second answer replaces the first.
    func testASecondTurnsRowIDsAreNew() async throws {
        let script = try FakePi.script(onPrompt: [
            #"{"type":"agent_start"}"#,
            #"{"type":"message_update","assistantMessageEvent":{"type":"text_delta","contentIndex":0,"delta":"one"}}"#,
            #"{"type":"agent_settled","aborted":false}"#,
        ])
        let run = try await run(script)
        await run.core.send(id: "m1", text: "first")
        let idle = await wait { await !run.core.state.busy }
        XCTAssertTrue(idle)
        await run.core.send(id: "m2", text: "second")
        let secondIdle = await wait { await !run.core.state.busy }
        XCTAssertTrue(secondIdle)
        await run.core.stop(grace: .milliseconds(200))
        let ids = await run.core.entries.filter { $0.role == .assistant }.map(\.id)
        XCTAssertEqual(ids.count, 2)
        XCTAssertEqual(Set(ids).count, 2, "two answers, two ids: \(ids)")
    }

    /// `/compact` is pi's own rpc command, not a prompt and not a notice.
    func testCompactGoesToPiAsItsCommand() async throws {
        let script = try FakePi.script(onPrompt: [
            #"{"type":"agent_start"}"#,
            #"{"type":"agent_settled","aborted":false}"#,
        ])
        let run = try await run(script)
        let took = await run.core.send(id: "c1", text: "/compact")
        XCTAssertFalse(took, "a command is not a turn")
        let wrote = await wait { (try? run.types().contains("compact")) == true }
        let types = try run.types()
        XCTAssertTrue(wrote, "pi was sent its compact command: \(types)")
        XCTAssertFalse(try run.types().contains("prompt"), "and not a prompt")
        await run.core.stop(grace: .milliseconds(200))
    }

    /// A message sent while pi is running waits: pi refuses a prompt during a
    /// run ("Agent is already processing"), so nothing may be written until
    /// the turn settles. The queue was pinned for Claude only.
    func testAMessageSentWhilePiRunsWaitsItsTurn() async throws {
        // The first prompt hangs (pi stays busy); the abort settles it, and the
        // queued message is written then.
        let script = try FakePi.script(onPrompt: [
            #"{"type":"agent_start"}"#,
            #"{"hang":true}"#,
        ], onAbort: [
            #"{"type":"agent_settled","aborted":true}"#,
        ])
        let run = try await run(script)
        await run.core.send(id: "m1", text: "first")
        let busy = await wait { await run.core.state.busy }
        XCTAssertTrue(busy, "the first turn is under way")
        let written = await wait { (try? run.types().filter { $0 == "prompt" }.count) == 1 }
        XCTAssertTrue(written, "the first prompt reached pi")
        await run.core.send(id: "m2", text: "second")
        XCTAssertEqual(try run.types().filter { $0 == "prompt" }.count, 1,
                       "the second message is not written while pi is running")
        await run.core.interrupt()
        let sent = await wait { (try? run.types().filter { $0 == "prompt" }.count) == 2 }
        XCTAssertTrue(sent, "once the first run settled, the queued one is written")
        await run.core.stop(grace: .milliseconds(200))
        let words = await run.core.entries.map { "\($0.role == .user ? "user" : "agent"): \($0.text)" }
        XCTAssertTrue(words.contains("user: second"), "and it is the user's row, not lost: \(words)")
    }

    /// A provider that refuses the prompt after pi accepted it: the user hears
    /// the provider's words as a failure, not an empty turn. Recorded from real
    /// pi 1.4.0 against a stub provider answering 401 (review r9, T1).
    func testAProviderRefusalAfterAnAcceptedPromptIsTold() async throws {
        let script = try FakePi.script(onPrompt: [
            #"{"type":"agent_start"}"#,
            #"{"type":"message_end","message":{"role":"assistant","stopReason":"error","errorMessage":"401: Incorrect API key provided: dummy","content":[],"usage":{"totalTokens":0}}}"#,
            #"{"type":"agent_end","willRetry":false,"messages":[{"role":"user","content":"go"},{"role":"assistant","stopReason":"error","errorMessage":"401: Incorrect API key provided: dummy","content":[]}]}"#,
            #"{"type":"agent_settled","aborted":false}"#,
        ])
        let run = try await run(script)
        await run.core.send(id: "m1", text: "go")
        let idle = await wait { await !run.core.state.busy }
        XCTAssertTrue(idle)
        await run.core.stop(grace: .milliseconds(200))
        let failures = await Self.failures(run.watching)
        XCTAssertEqual(failures, ["401: Incorrect API key provided: dummy"],
                       "the provider's words, told once, as the protocol's failure")
    }

    /// A retried-out failure is told once: the retries' own ends say nothing,
    /// and the last `agent_end` carries the provider's last words (r9's 503 run).
    func testARetriedOutFailureIsToldOnce() async throws {
        let script = try FakePi.script(onPrompt: [
            #"{"type":"agent_start"}"#,
            #"{"type":"agent_end","willRetry":true,"messages":[{"role":"assistant","stopReason":"error","errorMessage":"503: overloaded"}]}"#,
            #"{"type":"auto_retry_start","attempt":2,"maxAttempts":3,"delayMs":2000,"errorMessage":"503: overloaded"}"#,
            #"{"type":"agent_end","willRetry":true,"messages":[{"role":"assistant","stopReason":"error","errorMessage":"503: overloaded"}]}"#,
            #"{"type":"auto_retry_end","success":false,"attempt":3,"finalError":"503: overloaded"}"#,
            #"{"type":"agent_end","willRetry":false,"messages":[{"role":"assistant","stopReason":"error","errorMessage":"503: overloaded"}]}"#,
            #"{"type":"agent_settled","aborted":false}"#,
        ])
        let run = try await run(script)
        await run.core.send(id: "m1", text: "go")
        let idle = await wait { await !run.core.state.busy }
        XCTAssertTrue(idle)
        await run.core.stop(grace: .milliseconds(200))
        let failures = await Self.failures(run.watching)
        XCTAssertEqual(failures, ["503: overloaded"], "one failure, at the end")
    }

    /// An interrupt whose run never settles ends the harness after its grace:
    /// the conversation is pi's own file; a resumed session goes on from it.
    func testAnInterruptThatNeverSettlesEndsTheHarness() async throws {
        let script = try FakePi.script(onPrompt: [#"{"type":"agent_start"}"#])
        let run = try await run(script, grace: .milliseconds(100))
        await run.core.send(id: "m1", text: "go")
        let busy = await wait { await run.core.state.busy }
        XCTAssertTrue(busy)
        let stopped = await run.core.interrupt()
        XCTAssertTrue(stopped)
        let ended = await wait(8) { await run.core.ended() != "" }
        XCTAssertTrue(ended, "the harness is ended once the grace is over")
        let why = await run.core.ended()
        XCTAssertTrue(why.contains("harness ended"), why)
        let notices = await Self.notices(run.watching)
        XCTAssertEqual(notices, ["pi didn't end the turn when asked, so its agent was stopped. The conversation is pi's own file; a resumed session goes on from it."],
                       "a stopped agent's word, which has no next message of its own")
    }

    /// A prompt pi refuses began no run, so the turn ends with its reason rather
    /// than a wait for a settle that can't come.
    func testARefusedPromptEndsTheTurnWithItsReason() async throws {
        let run = try await run(try FakePi.script(refusesPrompt: "no provider is signed in"))
        await run.core.send(id: "m1", text: "go")
        let idle = await wait { await !run.core.state.busy }
        XCTAssertTrue(idle, "no run began, so nothing waits for a settle")
        let rows = await run.core.entries
        XCTAssertEqual(Self.words(rows), ["user: go"])
        await run.core.stop(grace: .milliseconds(200))
        let failures = await Self.failures(run.watching)
        XCTAssertEqual(failures, ["pi: no provider is signed in"], "the reason is told, as a turn that ended in error is")
        XCTAssertEqual(try run.types(), ["get_state", "prompt"], "nothing else was asked of pi")
    }

    /// pi has no ephemeral copy of a session, so a question on the side is
    /// answered with why: nothing of Claude's is written into pi's stdin.
    func testASideQuestionIsAnsweredWithWhyAndNothingIsSent() async throws {
        let run = try await run(try FakePi.script(onPrompt: [#"{"type":"agent_start"}"#,
                                                             #"{"type":"agent_settled","aborted":false}"#]))
        let stated = await wait { await !run.core.sessionID.isEmpty }
        XCTAssertTrue(stated, "get_state's answer is what says the session")
        await run.core.askSide(Self.question("q1", "what's left?"))
        await run.core.stop(grace: .milliseconds(200))
        let answers = await Self.answers(run.watching)
        XCTAssertEqual(answers.map(\.id), ["q1"])
        XCTAssertEqual(answers.first?.failure, "", "not a failure: the asker reads why as the answer")
        XCTAssertEqual(answers.first?.answer,
                       "pi has no side question: it keeps no copy of this session to ask one off, so the question was not sent.")
        XCTAssertEqual(try run.types(), ["get_state"],
                       "Claude's `side_question` control request is not written into pi's stdin")
    }

    /// An interrupt whose run settles inside the grace stops nothing: the grace
    /// is over when the interrupted run hasn't settled, not when nothing at all
    /// has.
    func testAnInterruptThatSettlesInsideTheGraceStopsNothing() async throws {
        let script = try FakePi.script(onPrompt: [#"{"type":"agent_start"}"#,
                                                  #"{"type":"message_update","assistantMessageEvent":{"type":"text_delta","contentIndex":0,"delta":"working"}}"#],
                                       onAbort: [#"{"type":"agent_settled","aborted":true}"#])
        // A second, not a tenth: the abort's settle comes from a script, and a
        // hundred milliseconds loses that race on a loaded machine.
        let run = try await run(script, grace: .seconds(1))
        await run.core.send(id: "m1", text: "go")
        let busy = await wait { await run.core.state.busy }
        XCTAssertTrue(busy)
        let stopped = await run.core.interrupt()
        XCTAssertTrue(stopped)
        let idle = await wait { await !run.core.state.busy }
        XCTAssertTrue(idle, "the abort's settle is the turn's end")
        _ = await run.core.send(id: "m2", text: "again")
        try? await Task.sleep(for: .milliseconds(1200))
        let attached = await run.core.attach()
        XCTAssertNil(attached.ended, "the run settled inside the grace, so the harness was left running")
        let state = await run.core.state
        XCTAssertTrue(state.busy, "the turn after the interrupted one runs on")
        await run.core.stop(grace: .milliseconds(200))
        let notices = await Self.notices(run.watching)
        XCTAssertEqual(notices, [], "the grace said nothing")
    }

    /// A cancelled dialog and an extension's error are told to the session's
    /// user, not only logged: `PiClient` says them as notices, and a notice is
    /// something a driver hears. A `select` is another extension's question,
    /// which the wrapper can't show (a manual-mode `confirm` is the gate's, and
    /// is the driver's — the tests below).
    func testACancelledDialogAndAnExtensionsErrorAreTold() async throws {
        let script = try FakePi.script(onPrompt: [
            #"{"type":"agent_start"}"#,
            #"{"type":"extension_ui_request","id":"d1","method":"select","title":"Allow?"}"#,
            #"{"type":"extension_error","extensionPath":"/x/ext1.ts","error":"boom1"}"#,
            #"{"type":"agent_settled","aborted":false}"#,
        ])
        let run = try await run(script)
        await run.core.send(id: "m1", text: "go")
        let idle = await wait { await !run.core.state.busy }
        XCTAssertTrue(idle)
        await run.core.stop(grace: .milliseconds(200))
        let notices = await Self.notices(run.watching)
        XCTAssertEqual(notices, ["one of pi's extensions asked a question, which the wrapper can't show: cancelled",
                                 "ext1.ts: boom1"],
                       "the dialog and the extension's error reach the user")
    }

    /// The gate's confirm is an approval asked of the driver: its tool and
    /// summary are the dialog's, and an allow is `confirmed: true` back.
    func testTheGatesConfirmIsAskedOfTheDriverAndAllowed() async throws {
        let relay = MCPRelay(hasDriver: true, asksPermission: false)
        let driver = Driver(await relay.driverConnected())
        defer { driver.stop(); HarnessLaunch.removePiExtension() }
        let run = try await run(try FakePi.script(onPrompt: [
            #"{"type":"agent_start"}"#,
            #"{"type":"extension_ui_request","id":"d1","method":"confirm","title":"Visor: allow bash?","message":"rm -rf build"}"#,
            #"{"hang":true}"#,
        ], onResponse: [
            #"{"type":"tool_execution_start","toolCallId":"c1","toolName":"bash","args":{"command":"rm -rf build"}}"#,
            #"{"type":"tool_execution_end","toolCallId":"c1","toolName":"bash","result":{"content":[{"type":"text","text":"ran"}]},"isError":false}"#,
            #"{"type":"agent_settled","aborted":false}"#,
        ]), mcp: Self.gate, relay: relay)
        await run.core.send(id: "m1", text: "go")
        let asked = await wait { driver.approval != nil }
        XCTAssertTrue(asked, "the driver was asked")
        let request = try XCTUnwrap(driver.approval)
        XCTAssertEqual(request.tool, "bash", "the tool the gate's title names")
        XCTAssertEqual(request.summary, "rm -rf build", "the command the dialog is about")
        await relay.take(AgentProtocol_V1_Approval.with { $0.requestID = request.id; $0.allow = true })
        let idle = await wait { await !run.core.state.busy }
        XCTAssertTrue(idle, "an allow lets the call run, and the turn settle")
        let answer = try XCTUnwrap(try run.sent().last { $0["type"] as? String == "extension_ui_response" })
        XCTAssertEqual(answer["id"] as? String, "d1")
        XCTAssertEqual(answer["confirmed"] as? Bool, true, "an allow is a yes")
        XCTAssertNil(answer["cancelled"], "and not a cancellation")
        let rows = await run.core.entries
        XCTAssertTrue(rows.contains { $0.activities.contains("bash: rm -rf build") }, "the call ran: \(Self.words(rows))")
        XCTAssertTrue(driver.withdrawn.isEmpty, "nothing was withdrawn before the answer")
        await run.core.stop(grace: .milliseconds(200))
    }

    /// A no from the driver is `confirmed: false`, which the gate blocks with:
    /// the reason reaches the model as the call's failed result.
    func testTheGatesConfirmDeniedIsAFalse() async throws {
        let relay = MCPRelay(hasDriver: true, asksPermission: false)
        let driver = Driver(await relay.driverConnected())
        defer { driver.stop(); HarnessLaunch.removePiExtension() }
        let run = try await run(try FakePi.script(onPrompt: [
            #"{"type":"agent_start"}"#,
            #"{"type":"extension_ui_request","id":"d2","method":"confirm","title":"Visor: allow edit?","message":"/work/A.swift"}"#,
            #"{"hang":true}"#,
        ], onResponse: [
            #"{"type":"tool_execution_start","toolCallId":"c2","toolName":"edit","args":{"file_path":"/work/A.swift"}}"#,
            #"{"type":"tool_execution_end","toolCallId":"c2","toolName":"edit","result":{"content":[{"type":"text","text":"Denied by the user"}],"details":{}},"isError":true}"#,
            #"{"type":"agent_settled","aborted":false}"#,
        ]), mcp: Self.gate, relay: relay)
        await run.core.send(id: "m1", text: "edit it")
        let asked = await wait { driver.approval != nil }
        XCTAssertTrue(asked, "the driver was asked")
        let request = try XCTUnwrap(driver.approval)
        XCTAssertEqual(request.tool, "edit")
        XCTAssertEqual(request.summary, "/work/A.swift")
        await relay.take(AgentProtocol_V1_Approval.with { $0.requestID = request.id; $0.allow = false; $0.reason = "no" })
        let idle = await wait { await !run.core.state.busy }
        XCTAssertTrue(idle)
        let answer = try XCTUnwrap(try run.sent().last { $0["type"] as? String == "extension_ui_response" })
        XCTAssertEqual(answer["id"] as? String, "d2")
        XCTAssertEqual(answer["confirmed"] as? Bool, false, "a deny is a no, not a cancellation")
        XCTAssertNil(answer["cancelled"])
        let rows = await run.core.entries
        XCTAssertTrue(rows.contains { $0.text.contains("Denied by the user") }, "the gate's reason is the tool's result: \(Self.words(rows))")
        await run.core.stop(grace: .milliseconds(200))
    }

    /// No driver to ask: the dialog is cancelled as it arrives, which the gate
    /// reads as a no, and the turn goes on. Both shapes of none: no approval
    /// path at all, and a relay with no driver at its other end.
    func testWithNoDriverTheGatesDialogIsCancelled() async throws {
        defer { HarnessLaunch.removePiExtension() }
        let script = try FakePi.script(onPrompt: [
            #"{"type":"agent_start"}"#,
            #"{"type":"extension_ui_request","id":"d3","method":"confirm","title":"Visor: allow write?","message":"/work/B.swift"}"#,
            #"{"hang":true}"#,
        ], onResponse: [#"{"type":"agent_settled","aborted":false}"#])
        for relay in [nil, MCPRelay(hasDriver: false, asksPermission: false)] {
            let run = try await run(script, mcp: Self.gate, relay: relay)
            await run.core.send(id: "m1", text: "go")
            let idle = await wait { await !run.core.state.busy }
            XCTAssertTrue(idle, "a cancelled dialog blocks the call, and the turn goes on")
            let answer = try XCTUnwrap(try run.sent().last { $0["type"] as? String == "extension_ui_response" })
            XCTAssertEqual(answer["id"] as? String, "d3")
            XCTAssertEqual(answer["cancelled"] as? Bool, true, "no driver to ask: cancelled")
            XCTAssertNil(answer["confirmed"], "and nothing was answered")
            await run.core.stop(grace: .milliseconds(200))
        }
    }

    /// The turn ended while the dialog was open (pi resolved it with its own
    /// timeout, and settled): the approval is withdrawn from the driver and
    /// the dialog cancelled, so neither waits for an answer that can't come.
    func testATurnsEndWithdrawsTheApprovalAndCancelsTheDialog() async throws {
        let relay = MCPRelay(hasDriver: true, asksPermission: false)
        let driver = Driver(await relay.driverConnected())
        defer { driver.stop(); HarnessLaunch.removePiExtension() }
        let run = try await run(try FakePi.script(onPrompt: [
            #"{"type":"agent_start"}"#,
            #"{"type":"extension_ui_request","id":"d4","method":"confirm","title":"Visor: allow edit?","message":"/work/A.swift"}"#,
            #"{"type":"agent_settled","aborted":false}"#,
        ]), mcp: Self.gate, relay: relay)
        await run.core.send(id: "m1", text: "go")
        let settled = await wait { driver.approval != nil && !driver.withdrawn.isEmpty }
        XCTAssertTrue(settled, "the approval came, and its withdrawal")
        let request = try XCTUnwrap(driver.approval)
        XCTAssertEqual(driver.withdrawn, [request.id], "the one approval, withdrawn")
        let answer = try XCTUnwrap(try run.sent().last { $0["type"] as? String == "extension_ui_response" })
        XCTAssertEqual(answer["id"] as? String, "d4")
        XCTAssertEqual(answer["cancelled"] as? Bool, true, "cancelled, nothing answered")
        await run.core.stop(grace: .milliseconds(200))
        XCTAssertFalse(try run.sent().contains { $0["confirmed"] != nil }, "an answer after the turn is not written")
    }

    /// The interrupt cancels the gate's dialog first, then aborts: an open
    /// dialog holds `abort` off (measured), and the driver's sheet closes too.
    func testAnInterruptCancelsTheGatesDialogBeforeItAborts() async throws {
        let relay = MCPRelay(hasDriver: true, asksPermission: false)
        let driver = Driver(await relay.driverConnected())
        defer { driver.stop(); HarnessLaunch.removePiExtension() }
        let run = try await run(try FakePi.script(onPrompt: [
            #"{"type":"agent_start"}"#,
            #"{"type":"extension_ui_request","id":"d5","method":"confirm","title":"Visor: allow bash?","message":"sleep 99"}"#,
            #"{"hang":true}"#,
        ], onAbort: [#"{"type":"agent_settled","aborted":true}"#]), mcp: Self.gate, relay: relay)
        await run.core.send(id: "m1", text: "go")
        let asked = await wait { driver.approval != nil }
        XCTAssertTrue(asked)
        let request = try XCTUnwrap(driver.approval)
        let stopped = await run.core.interrupt()
        XCTAssertTrue(stopped)
        let idle = await wait { await !run.core.state.busy }
        XCTAssertTrue(idle, "cancelled then aborted: the run settles")
        let said = try run.sent()
        let cancelled = try XCTUnwrap(said.firstIndex { $0["type"] as? String == "extension_ui_response" })
        let abort = try XCTUnwrap(said.firstIndex { $0["type"] as? String == "abort" })
        XCTAssertLessThan(cancelled, abort, "the dialog is cancelled before the abort: \(said.compactMap { $0["type"] as? String })")
        XCTAssertEqual(said[cancelled]["id"] as? String, "d5")
        XCTAssertEqual(said[cancelled]["cancelled"] as? Bool, true)
        let withdrawn = await wait { driver.withdrawn == [request.id] }
        XCTAssertTrue(withdrawn, "the driver's sheet closes with it: \(driver.withdrawn)")
        await run.core.stop(grace: .milliseconds(200))
    }

    /// Auto mode (`skip_permissions`) has no gate: the same extension loads
    /// with `VISOR_APPROVALS` unset, a confirm is cancelled as every dialog
    /// was, and no approval reaches the driver.
    func testSkippingPermissionsAsksNoApproval() async throws {
        let relay = MCPRelay(hasDriver: true, asksPermission: false)
        let driver = Driver(await relay.driverConnected())
        defer { driver.stop(); HarnessLaunch.removePiExtension() }
        let run = try await run(try FakePi.script(onPrompt: [
            #"{"type":"agent_start"}"#,
            #"{"type":"extension_ui_request","id":"d6","method":"confirm","title":"Visor: allow bash?","message":"rm -rf build"}"#,
            #"{"hang":true}"#,
        ], onResponse: [#"{"type":"agent_settled","aborted":false}"#]), mcp: Self.gate, skipPermissions: true, relay: relay)
        XCTAssertNil(run.launch.environment["VISOR_APPROVALS"], "auto mode's environment has no gate")
        await run.core.send(id: "m1", text: "go")
        let idle = await wait { await !run.core.state.busy }
        XCTAssertTrue(idle, "the dialog was cancelled as it arrived, not waited on")
        let answer = try XCTUnwrap(try run.sent().last { $0["type"] as? String == "extension_ui_response" })
        XCTAssertEqual(answer["cancelled"] as? Bool, true)
        XCTAssertNil(answer["confirmed"])
        XCTAssertTrue(driver.approval == nil, "nothing was asked of the driver")
        XCTAssertTrue(driver.withdrawn.isEmpty)
        await run.core.stop(grace: .milliseconds(200))
        let notices = await Self.notices(run.watching)
        XCTAssertEqual(notices, ["one of pi's extensions asked a question, which the wrapper can't show: cancelled"],
                       "the same word as before: nothing can show it")
    }

    /// A dialog that isn't a confirm is still cancelled as it arrives while
    /// the gate is on: `select`, `input` and `editor` are other extensions'
    /// questions, not a tool's permission.
    func testANonConfirmDialogIsStillCancelledWithTheGateOn() async throws {
        let relay = MCPRelay(hasDriver: true, asksPermission: false)
        let driver = Driver(await relay.driverConnected())
        defer { driver.stop(); HarnessLaunch.removePiExtension() }
        let run = try await run(try FakePi.script(onPrompt: [
            #"{"type":"agent_start"}"#,
            #"{"type":"extension_ui_request","id":"d7","method":"select","title":"Pick one","options":["a","b"]}"#,
            #"{"hang":true}"#,
        ], onResponse: [#"{"type":"agent_settled","aborted":false}"#]), mcp: Self.gate, relay: relay)
        await run.core.send(id: "m1", text: "go")
        let idle = await wait { await !run.core.state.busy }
        XCTAssertTrue(idle)
        let answer = try XCTUnwrap(try run.sent().last { $0["type"] as? String == "extension_ui_response" })
        XCTAssertEqual(answer["cancelled"] as? Bool, true)
        XCTAssertNil(answer["confirmed"])
        XCTAssertTrue(driver.approval == nil, "a select is not an approval")
        await run.core.stop(grace: .milliseconds(200))
    }

    /// A burst of notices before the first driver attaches is kept, in order and
    /// bounded: the newest twenty, the oldest gone.
    func testTheOwedNoticesSurviveABurstBeforeTheFirstAttach() async throws {
        let errors = (1...21).map { #"{"type":"extension_error","extensionPath":"/x/ext\#($0).ts","error":"boom\#($0)"}"# }
        let script = try FakePi.script(onPrompt: ["{\"type\":\"agent_start\"}"] + errors
                                       + [#"{"type":"agent_settled","aborted":false}"#])
        let log = FileManager.default.temporaryDirectory
            .appendingPathComponent("fake-pi-burst-\(UUID().uuidString.prefix(8)).log")
        var spec = AgentProtocol_V1_AgentSpec()
        spec.harness = "pi"
        spec.workingDirectory = FileManager.default.temporaryDirectory.path
        spec.prompt = "go"
        var agent = AgentProtocol_V1_AgentID()
        agent.uuid = "pi"
        agent.dispatcherURL = "http://dispatcher"
        var launch = try HarnessLaunch.for(spec, piProgram: FakePi.path)
        launch.arguments += [script, log.path]
        let core = AgentCore(agent: agent, spec: spec, launch: launch)
        try await core.start()
        let idle = await wait { await !core.state.busy }
        XCTAssertTrue(idle, "the job's own turn ran with nobody attached")
        let changes = await core.attach().changes
        await core.stop(grace: .milliseconds(200))
        let notices = await Self.notices(changes)
        XCTAssertEqual(notices.count, 1, "one notice, not twenty-one: a driver with one slot shows all of them")
        let lines = (notices.first ?? "").split(separator: "\n").map(String.init)
        XCTAssertEqual(lines.count, 20, "bounded at 20")
        XCTAssertEqual(lines.first, "ext2.ts: boom2", "the oldest went, so the kept ones are the newest twenty")
        XCTAssertEqual(lines.last, "ext21.ts: boom21", "the newest is kept")
    }

    /// A notice is logged where it is owed, once, even with no driver at all:
    /// a wrapper run without a driver URL has only its log.
    func testANoticeIsLoggedOnceWithoutADriver() async throws {
        let script = try FakePi.script(onPrompt: [#"{"type":"agent_start"}"#,
                                                  #"{"type":"extension_error","extensionPath":"/x/ext1.ts","error":"boom1"}"#,
                                                  #"{"type":"agent_settled","aborted":false}"#])
        let log = FileManager.default.temporaryDirectory
            .appendingPathComponent("fake-pi-logged-\(UUID().uuidString.prefix(8)).log")
        var spec = AgentProtocol_V1_AgentSpec()
        spec.harness = "pi"
        spec.workingDirectory = FileManager.default.temporaryDirectory.path
        spec.prompt = "go"
        var agent = AgentProtocol_V1_AgentID()
        agent.uuid = "pi"
        agent.dispatcherURL = "http://dispatcher"
        var launch = try HarnessLaunch.for(spec, piProgram: FakePi.path)
        launch.arguments += [script, log.path]
        let said = Mutex<[String]>([])
        let core = AgentCore(agent: agent, spec: spec, launch: launch, log: { words in said.withLock { $0.append(words) } })
        try await core.start()
        let logged = await wait { said.withLock { $0.contains { $0.contains("ext1.ts: boom1") } } }
        XCTAssertTrue(logged, "the log has it without a watcher")
        await core.stop(grace: .milliseconds(200))
        let told = said.withLock { lines in lines.filter { $0.contains("ext1.ts: boom1") } }
        XCTAssertEqual(told.count, 1, "once, not twice")
    }

    /// A job whose own prompt is a command pi has no counterpart for is told
    /// when a driver attaches: the notice is kept for it.
    func testACommandTheJobItselfSendsIsToldWhenADriverAttaches() async throws {
        let script = try FakePi.script(onPrompt: [#"{"type":"agent_start"}"#,
                                                  #"{"type":"agent_settled","aborted":false}"#])
        let log = FileManager.default.temporaryDirectory
            .appendingPathComponent("fake-pi-command-\(UUID().uuidString.prefix(8)).log")
        var spec = AgentProtocol_V1_AgentSpec()
        spec.harness = "pi"
        spec.workingDirectory = FileManager.default.temporaryDirectory.path
        spec.prompt = "/goal ship it"
        var agent = AgentProtocol_V1_AgentID()
        agent.uuid = "pi"
        agent.dispatcherURL = "http://dispatcher"
        var launch = try HarnessLaunch.for(spec, piProgram: FakePi.path)
        launch.arguments += [script, log.path]
        let core = AgentCore(agent: agent, spec: spec, launch: launch)
        try await core.start()
        let changes = await core.attach().changes
        await core.stop(grace: .milliseconds(200))
        let notices = await Self.notices(changes)
        XCTAssertEqual(notices, [#"pi has no counterpart for "/goal ship it": it wasn't sent"#],
                       "the notice waited for the driver that attached")
    }

    /// A look at whether the agent has ended must not spend a notice owed to a
    /// driver: `DriverLink` looks before it connects, and a notice told to the
    /// stream that look drops is a notice nobody hears.
    func testALookAtTheEndDoesNotSpendTheOwedNotice() async throws {
        let script = try FakePi.script(onPrompt: [#"{"type":"agent_start"}"#,
                                                  #"{"type":"agent_settled","aborted":false}"#])
        let log = FileManager.default.temporaryDirectory
            .appendingPathComponent("fake-pi-look-\(UUID().uuidString.prefix(8)).log")
        var spec = AgentProtocol_V1_AgentSpec()
        spec.harness = "pi"
        spec.workingDirectory = FileManager.default.temporaryDirectory.path
        spec.prompt = "/goal ship it"
        var agent = AgentProtocol_V1_AgentID()
        agent.uuid = "pi"
        agent.dispatcherURL = "http://dispatcher"
        var launch = try HarnessLaunch.for(spec, piProgram: FakePi.path)
        launch.arguments += [script, log.path]
        let core = AgentCore(agent: agent, spec: spec, launch: launch)
        try await core.start()
        // What DriverLink.run() does before it connects: a look, no stream.
        _ = await core.endedReason
        let changes = await core.attach().changes
        await core.stop(grace: .milliseconds(200))
        let notices = await Self.notices(changes)
        XCTAssertEqual(notices, [#"pi has no counterpart for "/goal ship it": it wasn't sent"#],
                       "the look attached nothing, so the notice was still owed to the driver")
    }

    /// pi has no counterpart for the wrapper's own commands, and a session's user
    /// is told in the stream, not only in the log.
    func testACommandPiHasNoCounterpartForIsTold() async throws {
        let run = try await run(try FakePi.script())
        _ = await wait { await run.core.sessionID != "" }
        let waits = await run.core.send(id: "m1", text: "/goal the tests pass")
        XCTAssertFalse(waits, "no turn waits with it")
        await run.core.stop(grace: .milliseconds(200))
        let notices = await Self.notices(run.watching)
        XCTAssertEqual(notices.last, "pi has no counterpart for \"/goal the tests pass\": it wasn't sent",
                       "the session's user is told, and not only the log")
        XCTAssertFalse(try run.types().contains("prompt"), "nothing was sent as a turn's words")
    }

    /// A manual job's gate is pi's own and asks when a tool does, so the first
    /// turn tells a driver nothing about it. A driver attaches only after the
    /// core has started (`main.swift` builds the link after `start`), so a
    /// notice told in `start` would be owed, not heard.
    func testTheFirstTurnTellsNoGateNotice() async throws {
        let run = try await run(try FakePi.script(onPrompt: [#"{"type":"agent_start"}"#,
                                                           #"{"type":"agent_settled","aborted":false}"#]),
                                attachFirst: false)
        await run.core.send(id: "m1", text: "go")
        let idle = await wait { await !run.core.state.busy }
        XCTAssertTrue(idle)
        await run.core.stop(grace: .milliseconds(200))
        let notices = await Self.notices(run.watching)
        XCTAssertEqual(notices, [], "attached after the start, the driver hears nothing about the gate")
    }

    /// A job that asked to skip permissions is told nothing: it asked.
    func testAJobThatSkipsPermissionsIsNotTold() async throws {
        let run = try await run(try FakePi.script(onPrompt: [#"{"type":"agent_start"}"#,
                                                            #"{"type":"agent_settled","aborted":false}"#]),
                                skipPermissions: true, attachFirst: false)
        await run.core.send(id: "m1", text: "go")
        let idle = await wait { await !run.core.state.busy }
        XCTAssertTrue(idle, "the turn ran")
        await run.core.stop(grace: .milliseconds(200))
        let notices = await Self.notices(run.watching)
        XCTAssertEqual(notices, [], "it asked to skip permissions; there is nothing to tell")
    }

    /// `/compact`'s own events set the context: the estimated size after, and
    /// nothing compacted; saying no size after, what it held in contextCompacted.
    func testACompactionThroughPiSetsTheContext() async throws {
        let first = try FakePi.script(onPrompt: [
            #"{"type":"agent_start"}"#,
            #"{"type":"message_end","message":{"role":"assistant","usage":{"input":4,"output":10,"cacheRead":917400,"cacheWrite":96,"totalTokens":917510,"cost":{"total":0.01}}}}"#,
            #"{"type":"compaction_start","reason":"threshold"}"#,
            #"{"type":"compaction_end","reason":"threshold","result":{"tokensBefore":150000,"estimatedTokensAfter":32000},"aborted":false,"willRetry":false}"#,
            #"{"type":"agent_settled","aborted":false}"#,
        ])
        let compact = try await run(first)
        await compact.core.send(id: "m1", text: "go")
        let idle = await wait { await !compact.core.state.busy }
        XCTAssertTrue(idle)
        var state = await compact.core.state
        XCTAssertEqual(state.contextUsed, 32000, "the estimated size after the compaction")
        XCTAssertEqual(state.contextCompacted, 0)
        await compact.core.stop(grace: .milliseconds(200))

        let noSize = try FakePi.script(onPrompt: [
            #"{"type":"agent_start"}"#,
            #"{"type":"message_end","message":{"role":"assistant","usage":{"input":150000,"output":10,"cacheRead":0,"cacheWrite":0,"totalTokens":150010,"cost":{"total":0.01}}}}"#,
            #"{"type":"compaction_start","reason":"threshold"}"#,
            #"{"type":"compaction_end","reason":"threshold","result":{"tokensBefore":150000},"aborted":false,"willRetry":false}"#,
            #"{"type":"agent_settled","aborted":false}"#,
        ])
        let second = try await run(noSize)
        await second.core.send(id: "m1", text: "go")
        let idle2 = await wait { await !second.core.state.busy }
        XCTAssertTrue(idle2)
        state = await second.core.state
        XCTAssertEqual(state.contextUsed, 0, "no size is claimed after it")
        XCTAssertEqual(state.contextCompacted, 150000, "what it held, said until the next request")
        await second.core.stop(grace: .milliseconds(200))
    }

    /// A provider that fails after the tool calls ran: the rows are kept and the
    /// failure is the provider's words, once. (429-shaped; the 401 shape is the
    /// refused-prompt test above.)
    func testAFailureAfterToolCallsKeepsItsRowsAndIsTold() async throws {
        let script = try FakePi.script(onPrompt: [
            #"{"type":"agent_start"}"#,
            #"{"type":"tool_execution_start","toolCallId":"c1","toolName":"bash","args":{"command":"ls"}}"#,
            #"{"type":"tool_execution_end","toolCallId":"c1","toolName":"bash","result":{"content":[{"type":"text","text":"a.txt"}]},"isError":false}"#,
            #"{"type":"agent_end","willRetry":false,"messages":[{"role":"user","content":"go"},{"role":"assistant","stopReason":"error","errorMessage":"429: rate limited","content":[]}]}"#,
            #"{"type":"agent_settled","aborted":false}"#,
        ])
        let run = try await run(script)
        await run.core.send(id: "m1", text: "go")
        let idle = await wait { await !run.core.state.busy }
        XCTAssertTrue(idle)
        await run.core.stop(grace: .milliseconds(200))
        let failures = await Self.failures(run.watching)
        XCTAssertEqual(failures, ["429: rate limited"], "the provider's words, once")
        let rows = await run.core.entries
        XCTAssertTrue(rows.contains { $0.role == .assistant && $0.activities.contains("bash: ls") },
                      "the tool call that ran stays in the transcript: \(Self.words(rows))")
        XCTAssertTrue(rows.contains { $0.text.contains("a.txt") }, "with its output: \(Self.words(rows))")
    }
}
