// An agent of the Agent Client Protocol (Antigravity's `agy acp`) through
// the wrapper, with a stand-in that plays recordings (Tests/FakeACP).

import AgentProtocol
@testable import AgentWrapper
import XCTest

final class ACPHarnessTests: XCTestCase {
    struct Run {
        let core: AgentCore
        let watching: AsyncStream<WrapperOutput>
        let log: URL

        func sent(_ method: String? = nil) -> [[String: Any]] {
            let text = (try? String(contentsOf: log, encoding: .utf8)) ?? ""
            let all = text.split(separator: "\n").compactMap { JSONText.object(String($0)) }
            return method.map { method in all.filter { $0["method"] as? String == method } } ?? all
        }

        /// What is told until the turn under way ends.
        func turn() async -> [WrapperOutput] {
            let watch = Task {
                var said: [WrapperOutput] = [], began = false
                for await output in watching {
                    said.append(output)
                    guard case .state(let state) = output else { continue }
                    if state.busy { began = true } else if began { break }
                }
                return said
            }
            let timeout = Task {
                try await Task.sleep(for: .seconds(10))
                watch.cancel()
            }
            defer { timeout.cancel() }
            return await watch.value
        }
    }

    static let session = #"{"sessionId":"s-1","configOptions":[{"id":"m","name":"Model","category":"model","type":"select","currentValue":"neon","options":[{"value":"neon","name":"Neon"},{"value":"other","name":"Other"}]},{"id":"t","name":"Thinking","category":"thought_level","type":"select","currentValue":"low","options":[{"group":"g","name":"G","options":[{"value":"low","name":"Low"},{"value":"high","name":"High"}]}]}]}"#

    static let turn = [
        #"{"sessionUpdate":"agent_thought_chunk","content":{"type":"text","text":"Lis"}}"#,
        #"{"sessionUpdate":"agent_thought_chunk","content":{"type":"text","text":"ting"}}"#,
        #"{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"I'll list"}}"#,
        #"{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":" them."}}"#,
        #"{"sessionUpdate":"tool_call","toolCallId":"c1","title":"ls","kind":"execute","status":"pending","rawInput":{"command":"ls"}}"#,
        #"{"sessionUpdate":"tool_call_update","toolCallId":"c1","status":"completed","content":[{"type":"content","content":{"type":"text","text":"a\nb"}}]}"#,
        #"{"sessionUpdate":"usage_update","used":1200,"size":100000}"#,
        #"{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"Two files."}}"#,
        #"{"stop":"end_turn"}"#,
    ]

    func run(_ turns: [[String]], session: String = ACPHarnessTests.session, sessionError: String? = nil, resume: String = "",
             fork: Bool = false, acts: Bool = false, model: String = "", effort: String = "", relay: MCPRelay? = nil) async throws -> Run {
        let folder = FileManager.default.temporaryDirectory
        let name = UUID().uuidString.prefix(8)
        let recording = folder.appendingPathComponent("acp-recording-\(name).json")
        let log = folder.appendingPathComponent("fake-acp-\(name).log")
        let refused = sessionError.map { #","sessionError":"# + $0 } ?? ""
        let played = turns.map { "[" + $0.joined(separator: ",") + "]" }.joined(separator: ",")
        try Data(#"{"session":\#(session),"turns":[\#(played)]\#(refused)}"#.utf8).write(to: recording)
        var spec = AgentProtocol_V1_AgentSpec()
        spec.harness = "antigravity"
        spec.workingDirectory = folder.path
        spec.resumeSessionID = resume
        spec.forkSession = fork
        spec.skipPermissions = acts
        spec.model = model
        spec.effort = effort
        var agent = AgentProtocol_V1_AgentID()
        agent.uuid = "acp"
        agent.dispatcherURL = "http://dispatcher"
        let program = URL(fileURLWithPath: FakeCodex.path).deletingLastPathComponent().appendingPathComponent("FakeACP").path
        var launch = try HarnessLaunch.antigravity(spec, program: program, mcp: .init(command: "/bin/agent-wrapper", socket: "/tmp/s"))
        launch.arguments += [recording.path, log.path]
        let core = AgentCore(agent: agent, spec: spec, launch: launch, approvals: relay)
        let watching = await core.attach().changes
        try await core.start()
        return Run(core: core, watching: watching, log: log)
    }

    func testATurnsWordsToolsAndEnd() async throws {
        let run = try await run([Self.turn], model: "other", effort: "high")
        await run.core.send(id: "1", text: "list the files")
        let said = await run.turn()
        let rows = await run.core.entries
        XCTAssertEqual(rows.map(\.text), ["list the files", "I'll list them.", "", "a\nb", "Two files."])
        XCTAssertEqual(rows[1].thinking, "Listing")
        XCTAssertEqual(rows[2].toolUse.name, "Bash")
        XCTAssertEqual(rows[2].activities, ["ls"])
        XCTAssertEqual(rows[3].toolResult.toolUseID, rows[2].toolUse.id)
        XCTAssertEqual(rows[1].messageID, rows[2].messageID)
        let state = await run.core.state
        XCTAssertFalse(state.busy)
        XCTAssertTrue(state.tools.isEmpty)
        XCTAssertEqual(state.contextUsed, 1200)
        XCTAssertEqual(state.contextLimit, 100_000)
        XCTAssertFalse(said.contains { if case .failure = $0 { true } else { false } })
        let session = await run.core.sessionID
        XCTAssertEqual(session, "s-1")
        // Its MCP server, and the model and effort by the session's options.
        let made = try XCTUnwrap(run.sent("session/new").first?["params"] as? [String: Any])
        XCTAssertEqual((made["mcpServers"] as? [[String: Any]])?.map { $0["name"] as? String }, ["visor"])
        let chosen = run.sent("session/set_config_option").compactMap { $0["params"] as? [String: Any] }
        XCTAssertEqual(chosen.map { $0["configId"] as? String }, ["m", "t"])
        XCTAssertEqual(chosen.map { $0["value"] as? String }, ["other", "high"])
        await run.core.stop()
    }

    func testAnInterruptEndsTheTurnAndTheNextGoesOn() async throws {
        let run = try await run([[#"{"hang":true}"#], Self.turn])
        await run.core.send(id: "1", text: "wait")
        for _ in 0..<100 where run.sent("session/prompt").isEmpty { try await Task.sleep(for: .milliseconds(50)) }
        await run.core.interrupt()
        await run.core.send(id: "2", text: "again")
        for _ in 0..<100 {
            if await run.core.entries.last?.text == "Two files." { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        let texts = await run.core.entries.map(\.text)
        XCTAssertEqual(texts.prefix(2), ["wait", "again"])
        XCTAssertEqual(texts.last, "Two files.")
        XCTAssertEqual(run.sent("session/cancel").count, 1)
        await run.core.stop()
    }

    func testSignedOutSaysHowToSignIn() async throws {
        let run = try await run([], sessionError: #"{"code":-32000,"message":"Authentication required"}"#)
        await run.core.send(id: "1", text: "hello")
        let said = await run.turn()
        let failures = said.compactMap { if case .failure(let words) = $0 { words } else { nil } }
        XCTAssertEqual(failures, ["Antigravity could not start a session: Authentication required. Please run /login"])
        XCTAssertTrue(run.sent("session/prompt").isEmpty)
        await run.core.stop()
    }

    func testAResumedSessionIsNotToldAgainAndAForkHasItsOwnID() async throws {
        let resumed = try await run([Self.turn], session: "{}", resume: "s-0")
        await resumed.core.send(id: "1", text: "on")
        _ = await resumed.turn()
        XCTAssertEqual((resumed.sent("session/resume").first?["params"] as? [String: Any])?["sessionId"] as? String, "s-0")
        XCTAssertEqual((resumed.sent("session/prompt").first?["params"] as? [String: Any])?["sessionId"] as? String, "s-0")
        await resumed.core.stop()
        let forked = try await run([Self.turn], resume: "s-0", fork: true)
        await forked.core.send(id: "1", text: "on")
        _ = await forked.turn()
        let session = await forked.core.sessionID
        XCTAssertEqual(session, "s-1")
        XCTAssertEqual((forked.sent("session/prompt").first?["params"] as? [String: Any])?["sessionId"] as? String, "s-1")
        await forked.core.stop()
    }

    // MARK: - Permissions, on the client alone

    static let permission = #"{"jsonrpc":"2.0","id":7,"method":"session/request_permission","params":{"sessionId":"s","toolCall":{"toolCallId":"c1","title":"rm a","kind":"execute","rawInput":{"command":"rm a"}},"options":[{"optionId":"ever","name":"Always","kind":"allow_always"},{"optionId":"yes","name":"Yes","kind":"allow_once"},{"optionId":"no","name":"No","kind":"reject_once"}]}}"#

    func client(asks: Bool) -> ACPClient {
        var client = ACPClient(name: "Antigravity", settings: .init(folder: "/work", asks: asks, model: "", effort: ""))
        _ = client.open(resume: "s", fork: false, at: "")
        _ = client.turn("go")
        return client
    }

    func chosen(_ lines: [String]) -> [String?] {
        lines.map { ((JSONText.object($0)?["result"] as? [String: Any])?["outcome"] as? [String: Any]).flatMap { ($0["optionId"] ?? $0["outcome"]) as? String } }
    }

    func testAPermissionIsTheDriversAndNeverForGood() {
        var client = client(asks: true)
        let (events, lines) = client.take(Self.permission)
        XCTAssertEqual(events, [.approval(id: "7", tool: "Bash", summary: "rm a", inputJSON: #"{"command":"rm a"}"#, toolUseID: "c1")])
        XCTAssertTrue(lines.isEmpty)
        XCTAssertEqual(chosen(client.answer("7", .allow(updatedInputJSON: ""))), ["yes"])
        XCTAssertTrue(client.answer("7", .allow(updatedInputJSON: "")).isEmpty)
        _ = client.take(Self.permission)
        XCTAssertEqual(chosen(client.answer("7", .deny("no"))), ["no"])
        // A stopped turn's question is answered as the protocol has it.
        _ = client.take(Self.permission)
        XCTAssertEqual(chosen(Array(client.interrupt().dropFirst())), ["cancelled"])
    }

    /// Offered only "always" and "never", neither is chosen, whoever answers.
    func testARuleForGoodIsNeverSet() {
        let forGood = #"{"jsonrpc":"2.0","id":7,"method":"session/request_permission","params":{"sessionId":"s","toolCall":{"toolCallId":"c1","title":"rm a"},"options":[{"optionId":"ever","name":"Always","kind":"allow_always"},{"optionId":"never","name":"Never","kind":"reject_always"}]}}"#
        var asking = client(asks: true)
        _ = asking.take(forGood)
        XCTAssertEqual(chosen(asking.answer("7", .allow(updatedInputJSON: ""))), ["cancelled"])
        _ = asking.take(forGood)
        XCTAssertEqual(chosen(asking.answer("7", .deny("no"))), ["cancelled"])
        var acting = client(asks: false)
        XCTAssertEqual(chosen(acting.take(forGood).lines), ["cancelled"])
    }

    func testAServerLeftOutIsSaidOnceByName() {
        var client = ACPClient(name: "Antigravity", settings: .init(folder: "/work", asks: true, model: "", effort: "", leftOut: ["nimbus"]))
        _ = client.open(resume: "s", fork: false, at: "")
        _ = client.turn("go")
        let word = #"{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s","update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"Hi"}}}}"#
        XCTAssertEqual(client.take(word).events, [
            .said("Antigravity doesn't have the tools of nimbus here: that server needs a token, which it isn't given."), .responding,
        ])
        XCTAssertTrue(client.take(word).events.isEmpty)
    }

    func testAnAgentThatActsIsAllowedOnce() {
        var client = client(asks: false)
        let (events, lines) = client.take(Self.permission)
        XCTAssertTrue(events.isEmpty)
        XCTAssertEqual(chosen(lines), ["yes"])
    }

    func testARefusedModelIsSaidAndTheSessionStaysOnItsOwn() {
        var client = ACPClient(name: "Antigravity", settings: .init(folder: "/work", asks: true, model: "", effort: ""))
        _ = client.open(resume: "", fork: false, at: "")
        _ = client.take(#"{"jsonrpc":"2.0","id":2,"result":\#(Self.session)}"#)
        XCTAssertEqual(client.change(model: "gone", effort: "").count, 1)
        let (events, _) = client.take(#"{"jsonrpc":"2.0","id":3,"error":{"code":-32602,"message":"no such model"}}"#)
        XCTAssertEqual(events, [.said("Antigravity didn't take the model gone: no such model"), .model("neon")])
    }

    func testWhatIsNotOfferedIsRefused() {
        var client = client(asks: false)
        let (_, lines) = client.take(#"{"jsonrpc":"2.0","id":"x","method":"fs/read_text_file","params":{"path":"/etc/passwd"}}"#)
        XCTAssertEqual((JSONText.object(lines[0])?["error"] as? [String: Any])?["code"] as? Int, -32601)
    }

    func testItsLaunch() throws {
        var spec = AgentProtocol_V1_AgentSpec()
        spec.harness = "antigravity"
        spec.mcpServers = ["open": #"{"type":"http","url":"http://a/mcp"}"#,
                           "secret": #"{"type":"http","url":"http://b/mcp","bearerTokenEnvVar":"B"}"#]
        let launch = try HarnessLaunch.antigravity(spec, program: "/bin/agy", environment: ["AGENT_ANTIGRAVITY_DIR": "/s/agy"])
        XCTAssertEqual(launch.arguments, ["acp", "--process-per-session", "--disable-telemetry", "--gemini-dir", "/s/agy"])
        XCTAssertTrue(launch.acp?.servers.contains("http://a/mcp") == true)
        XCTAssertFalse(launch.acp?.servers.contains("http://b/mcp") == true)
        XCTAssertEqual(launch.acp?.leftOut, ["secret"])
    }
}
