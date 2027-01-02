// Codex's app-server lines as the wrapper reads them (CodexLine, ported from
// Visor's CodexOutput with its edge cases), its commands, and how the codex
// harness is started.

import AgentProtocol
@testable import AgentWrapper
import XCTest

final class CodexLineTests: XCTestCase {
    func read(_ line: String) -> [CodexLine] { CodexLine.read(line).lines }

    func testARetriedErrorIsNoFailureYet() {
        XCTAssertEqual(read(#"{"method":"error","params":{"error":{"message":"Reconnecting... 2/5"},"willRetry":true,"threadId":"t"}}"#), [])
        XCTAssertEqual(read(#"{"method":"error","params":{"error":{"message":"401"},"willRetry":false,"threadId":"t"}}"#), [.failure("401")])
    }

    func testAnInterruptedTurnIsNoFailure() {
        XCTAssertEqual(read(#"{"method":"turn/completed","params":{"turn":{"id":"u","status":"interrupted","error":{"message":"aborted"}}}}"#),
                       [.turnCompleted(id: "u", failure: nil, interrupted: true)])
        XCTAssertEqual(read(#"{"method":"turn/completed","params":{"turn":{"id":"u","status":"failed","error":{"message":"401"}}}}"#),
                       [.turnCompleted(id: "u", failure: "401", interrupted: false)])
        XCTAssertEqual(read(#"{"method":"turn/completed","params":{"turn":{"id":"u","status":"failed","error":null}}}"#),
                       [.turnCompleted(id: "u", failure: "the turn failed", interrupted: false)])
    }

    func testRepliesAndTheirThreadTurnAndModel() {
        XCTAssertEqual(read(#"{"id":2,"result":{"thread":{"id":"t"},"model":"gpt-6.1-sol"}}"#),
                       [.reply(id: 2, thread: "t", turn: nil, model: "gpt-6.1-sol", error: nil)])
        XCTAssertEqual(read(#"{"id":3,"error":{"code":-32600,"message":"no such thread"}}"#),
                       [.reply(id: 3, thread: nil, turn: nil, model: nil, error: "no such thread")])
    }

    func testToolsLabels() {
        XCTAssertEqual(read(#"{"method":"item/started","params":{"item":{"type":"commandExecution","id":"c","command":"swift test\n--parallel"}}}"#),
                       [.toolStarted(id: "c", name: "Bash", label: "Bash: swift test", inputJSON: #"{"command":"swift test\n--parallel"}"#)])
        guard case .toolStarted(_, let name, let label, _) = read(
            #"{"method":"item/started","params":{"item":{"type":"mcpToolCall","id":"m","server":"visor","tool":"gh__pr_create","arguments":{"title":"Fix"}}}}"#).first
        else { return XCTFail("no tool") }
        XCTAssertEqual(name, "gh__pr_create")
        XCTAssertEqual(label, "gh: pr_create — Fix", "a proxied tool by its server and its own name")
        XCTAssertEqual(read(#"{"method":"item/started","params":{"item":{"type":"collabAgentToolCall","id":"w","tool":"wait"}}}"#),
                       [.toolStarted(id: "w", name: "Wait", label: "Waiting: its subagents", inputJSON: "{}")])
        XCTAssertEqual(read(#"{"method":"item/started","params":{"item":{"type":"collabAgentToolCall","id":"s","tool":"spawnAgent"}}}"#), [])
    }

    func testTheContextAndItsCompaction() {
        XCTAssertEqual(read(#"{"method":"thread/tokenUsage/updated","params":{"tokenUsage":{"last":{"totalTokens":500},"total":{"totalTokens":900},"modelContextWindow":272000}}}"#),
                       [.tokens(used: 500, limit: 272_000)])
        XCTAssertEqual(read(#"{"method":"thread/tokenUsage/updated","params":{"tokenUsage":{"last":{"totalTokens":0},"total":{"totalTokens":0}}}}"#), [])
        XCTAssertEqual(read(#"{"method":"thread/compacted","params":{"threadId":"t","turnId":"u"}}"#), [.compacted])
        XCTAssertEqual(read(#"{"method":"item/started","params":{"item":{"type":"contextCompaction","id":"k"}}}"#), [.compacting])
        XCTAssertEqual(read(#"{"method":"item/completed","params":{"item":{"type":"contextCompaction","id":"k"}}}"#),
                       [.compacted, .itemCompleted(id: "k", reasoning: false)])
    }

    func testTheServersRequests() {
        guard case .approval(let id, let approval) = read(
            #"{"id":4,"method":"applyPatchApproval","params":{"conversationId":"t","callId":"p","fileChanges":{"/w/b.txt":{},"/w/a.txt":{}}}}"#).first
        else { return XCTFail("no approval") }
        XCTAssertEqual(id, "4")
        XCTAssertEqual(approval.tool, "Edit")
        XCTAssertEqual(approval.summary, "a.txt, b.txt")
        XCTAssertEqual(read(#"{"id":"e","method":"mcpServer/elicitation/request","params":{}}"#),
                       [.asked(rpcID: #""e""#, method: "mcpServer/elicitation/request")])
        XCTAssertEqual(read(#"{"method":"serverRequest/resolved","params":{"threadId":"t","requestId":4}}"#), [.resolved(rpcID: "4")])
    }

    func testTheThreadALineIsOf() {
        XCTAssertEqual(CodexLine.read(#"{"method":"item/agentMessage/delta","params":{"threadId":"sub","itemId":"m","delta":"4"}}"#).thread, "sub")
    }

    func testCommands() {
        XCTAssertEqual(CodexCommand("/goal"), .showGoal)
        XCTAssertEqual(CodexCommand("/goal Ship it"), .setGoal("Ship it"))
        XCTAssertEqual(CodexCommand(" /goal pause"), .pauseGoal)
        XCTAssertEqual(CodexCommand("/compact"), .compact)
        XCTAssertEqual(CodexCommand("/review"), .review(nil))
        XCTAssertEqual(CodexCommand("/review the tests"), .review("the tests"))
        XCTAssertNil(CodexCommand("/model gpt-6"), "anything else goes as typed")
        XCTAssertNil(CodexCommand("goal"))
    }

    /// "ori-claude" and "ori-codex": the same program with the same
    /// arguments, started by Ori, which finds it first on PATH.
    func testTheLaunchThroughOri() throws {
        for (harness, name) in [("ori-claude", "claude"), ("ori-codex", "codex")] {
            var spec = AgentProtocol_V1_AgentSpec()
            spec.harness = name
            spec.model = "anthropic/claude-x"
            let plain = try HarnessLaunch.for(spec, claudeProgram: "/opt/a/claude", codexProgram: "/opt/a/codex")
            spec.harness = harness
            let through = try HarnessLaunch.for(spec, claudeProgram: "/opt/a/claude", codexProgram: "/opt/a/codex", oriProgram: "/opt/b/ori")
            XCTAssertEqual(through.executable, "/opt/b/ori")
            XCTAssertEqual(through.arguments, [name, "--"] + plain.arguments)
            XCTAssertEqual(through.codex, plain.codex)
            XCTAssertEqual(through.environment["PATH"]?.hasPrefix("/opt/a:"), true)
            XCTAssertEqual(["ORI_TELEMETRY", "ORI_DISABLE_UPDATES", "ORI_NO_UPDATE_CHECK"].map { through.environment[$0] }, ["0", "1", "1"])
            XCTAssertEqual(HarnessLaunch.family(of: harness).name, name)
            XCTAssertThrowsError(try HarnessLaunch.throughOri(plain, as: name, path: "/nowhere")) {
                XCTAssertEqual($0 as? HarnessLaunch.Problem, .notFound("ori"))
            }
        }
    }

    /// Started as Visor starts it: `app-server`, its questions on, and the
    /// MCP server "visor" when there is one; full access only acting in a
    /// container.
    func testTheLaunch() throws {
        var spec = AgentProtocol_V1_AgentSpec()
        spec.harness = "codex"
        let mcp = HarnessLaunch.MCP(command: "/usr/local/bin/agent-wrapper", socket: "/tmp/agent-mcp-1/mcp.sock")
        let asking = try HarnessLaunch.codex(spec, program: "/bin/codex", mcp: mcp, contained: true)
        XCTAssertEqual(asking.executable, "/bin/codex")
        XCTAssertEqual(asking.arguments, [
            "app-server", "-c", "features.default_mode_request_user_input=true", "-c", "suppress_unstable_features_warning=true",
            "-c", #"mcp_servers.visor.command="/usr/local/bin/agent-wrapper""#, "-c", #"mcp_servers.visor.args=["mcp"]"#,
            "-c", #"mcp_servers.visor.env={AGENT_MCP_SOCKET="/tmp/agent-mcp-1/mcp.sock"}"#,
        ])
        XCTAssertEqual(asking.environment, ["AGENT_MCP_SOCKET": "/tmp/agent-mcp-1/mcp.sock"])
        XCTAssertEqual(asking.codex, HarnessLaunch.Codex(approvalPolicy: "on-request", sandbox: "workspace-write"))
        spec.skipPermissions = true
        XCTAssertEqual(try HarnessLaunch.codex(spec, program: "/bin/codex", contained: true).codex,
                       HarnessLaunch.Codex(approvalPolicy: "never", sandbox: "danger-full-access"))
        XCTAssertEqual(try HarnessLaunch.codex(spec, program: "/bin/codex", contained: false).codex,
                       HarnessLaunch.Codex(approvalPolicy: "never", sandbox: "workspace-write"), "on the computer itself, Codex's sandbox")
        XCTAssertThrowsError(try HarnessLaunch.codex(spec, path: "/nowhere"))
        XCTAssertTrue(HarnessLaunch.inContainer(environment: ["AGENT_IN_CONTAINER": "1"]))
        XCTAssertFalse(HarnessLaunch.inContainer(environment: ["VISOR_IN_CONTAINER": "0"]))
    }

    func testNativeCodexHasNetworkingWithinTheWorkspaceSandbox() throws {
        var spec = AgentProtocol_V1_AgentSpec()
        spec.harness = "codex"
        let base = ["app-server"] + CodexClient.questionArguments
        for acting in [false, true] {
            spec.skipPermissions = acting
            let native = try HarnessLaunch.codex(spec, program: "/bin/codex", contained: false)
            let container = try HarnessLaunch.codex(spec, program: "/bin/codex", contained: true)
            XCTAssertEqual(native.arguments, base + ["-c", "sandbox_workspace_write.network_access=true"])
            XCTAssertEqual(container.arguments, base)
            XCTAssertEqual(native.codex?.sandbox, "workspace-write")
            XCTAssertEqual(container.codex?.sandbox, acting ? "danger-full-access" : "workspace-write")
            XCTAssertEqual(native.codex?.approvalPolicy, acting ? "never" : "on-request")
            XCTAssertEqual(container.codex?.approvalPolicy, native.codex?.approvalPolicy)
            XCTAssertEqual(try HarnessLaunch.for(spec, codexProgram: "/bin/codex"),
                           HarnessLaunch.inContainer() ? container : native)
        }
    }

    /// The job's further MCP servers, as Codex takes them: an HTTP server's
    /// URL, and its bearer token's variable (never the token), after the
    /// wrapper's own "visor"; "visor" itself, a name that isn't a plain key,
    /// an entry with no URL or a variable that isn't a name, left out.
    func testFurtherMCPServers() throws {
        var spec = AgentProtocol_V1_AgentSpec()
        spec.harness = "codex"
        spec.mcpServers = [
            "nimbus": #"{"type":"http","url":"http://mcp.agent.internal/mcp/nimbus","bearerTokenEnvVar":"VISOR_MCP_TOKEN"}"#,
            "plain": #"{"type":"http","url":"https://example.invalid/mcp"}"#,
            "visor": #"{"type":"http","url":"http://elsewhere"}"#,
            "bad name": #"{"url":"http://x"}"#,
            "nourl": #"{"type":"stdio","command":"x"}"#,
            "badvar": #"{"url":"http://y","bearerTokenEnvVar":"A=B; rm"}"#,
            "notjson": "nope",
        ]
        let mcp = HarnessLaunch.MCP(command: "/w", socket: "/s")
        let launch = try HarnessLaunch.codex(spec, program: "/bin/codex", mcp: mcp, contained: true)
        XCTAssertEqual(Array(launch.arguments.suffix(8)), [
            "-c", #"mcp_servers.badvar.url="http://y""#,
            "-c", #"mcp_servers.nimbus.url="http://mcp.agent.internal/mcp/nimbus""#,
            "-c", #"mcp_servers.nimbus.bearer_token_env_var="VISOR_MCP_TOKEN""#,
            "-c", #"mcp_servers.plain.url="https://example.invalid/mcp""#,
        ])
        XCTAssertFalse(launch.arguments.contains { $0.contains("elsewhere") || $0.contains("bad name") || $0.contains("nourl") })
        XCTAssertEqual(launch.arguments.filter { $0.hasPrefix("mcp_servers.visor.") }.count, 3, "the wrapper's own visor alone")
    }

    /// Acting (skip_permissions), Codex is told to approve the tools of the
    /// servers the wrapper adds, by name, in a container or not; asking, it
    /// is told nothing, and no other server is ever named.
    func testItsOwnServersAreApprovedOnlyWhenItActs() throws {
        var spec = AgentProtocol_V1_AgentSpec()
        spec.mcpServers = ["plain": #"{"type":"http","url":"https://example.invalid/mcp"}"#, "nourl": #"{"command":"x"}"#]
        let mcp = HarnessLaunch.MCP(command: "/w", socket: "/s")
        for harness in ["codex", "ori-codex"] {
            spec.harness = harness
            for acts in [false, true] {
                spec.skipPermissions = acts
                let launch = try HarnessLaunch.for(spec, codexProgram: "/bin/codex", oriProgram: "/bin/ori", mcp: mcp)
                XCTAssertEqual(launch.arguments.filter { $0.contains("approval") }, acts ? [
                    #"mcp_servers.visor.default_tools_approval_mode="approve""#,
                    #"mcp_servers.plain.default_tools_approval_mode="approve""#,
                ] : [], "\(harness), acting: \(acts)")
            }
        }
        spec.harness = "codex"
        for contained in [false, true] {
            let alone = try HarnessLaunch.codex(spec, program: "/bin/codex", contained: contained)
            XCTAssertEqual(alone.arguments.filter { $0.contains("approval") },
                           [#"mcp_servers.plain.default_tools_approval_mode="approve""#], "no server of its own, none named")
        }
    }

    /// The client: a turn asked before the thread has its id waits for it;
    /// an interrupt before the turn has its id waits for that.
    func testTheClientWaitsForTheThreadAndTheTurn() {
        var client = CodexClient(settings: .init(folder: "/w", approvalPolicy: "never", sandbox: "workspace-write", model: "m", effort: ""))
        let opening = client.open(resume: "")
        XCTAssertEqual(opening.count, 3)
        XCTAssertEqual(client.turn("hi"), [], "no thread yet")
        XCTAssertEqual(client.interrupt(), [], "no turn yet")
        let started = client.take(#"{"id":2,"result":{"thread":{"id":"t"},"model":"m"}}"#)
        XCTAssertEqual(started.events, [.model("m"), .session("t")])
        XCTAssertEqual(started.lines.count, 3, "the turn, then the account's reads")
        XCTAssertTrue(started.lines[0].contains(#""method":"turn/start""#))
        XCTAssertTrue(started.lines[1].contains(#""method":"account/read""#))
        XCTAssertTrue(started.lines[2].contains(#""method":"account/rateLimits/read""#))
        XCTAssertTrue(started.lines[0].contains(#""model":"m""#))
        let begun = client.take(#"{"id":3,"result":{"turn":{"id":"u"}}}"#)
        XCTAssertEqual(begun.events, [])
        XCTAssertEqual(begun.lines.count, 1, "the interrupt asked for, now")
        XCTAssertTrue(begun.lines[0].contains(#""method":"turn/interrupt""#))
        XCTAssertTrue(begun.lines[0].contains(#""turnId":"u""#))
        // Codex's own turn (its goal's) is one it began itself.
        _ = client.take(#"{"method":"turn/completed","params":{"threadId":"t","turn":{"id":"u","status":"interrupted"}}}"#)
        XCTAssertEqual(client.take(#"{"method":"turn/started","params":{"threadId":"t","turn":{"id":"g"}}}"#).events, [.turnBegan])
    }

    /// A command's refusal is said to the user (a notice); one taken, only
    /// logged; one before the thread is ready says so. The goal met is said
    /// once (a row's worth), whatever else Codex says of it.
    func testCommandsAreAnsweredAndAGoalMetIsSaid() throws {
        var client = CodexClient(settings: .init(folder: "/w", approvalPolicy: "never", sandbox: "workspace-write", model: "", effort: ""))
        _ = client.open(resume: "")
        XCTAssertNotNil(client.command(.setGoal("Ship M1")).notice, "no thread yet: said")
        _ = client.take(#"{"id":2,"result":{"thread":{"id":"t"},"model":"m"}}"#)
        func id(of line: String) throws -> Int {
            let object = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any])
            return try XCTUnwrap(object["id"] as? Int)
        }
        let set = client.command(.setGoal("Ship M1"))
        XCTAssertNil(set.notice)
        let line = try XCTUnwrap(set.lines.first)
        XCTAssertTrue(line.contains(#""method":"thread/goal/set""#) && line.contains(#""objective":"Ship M1""#))
        let refused = client.take(#"{"id":\#(try id(of: line)),"error":{"code":-1,"message":"goals are off"}}"#)
        XCTAssertEqual(refused.events, [.said("Codex didn't take /goal: goals are off")])
        let again = try XCTUnwrap(client.command(.setGoal("Ship M1")).lines.first)
        XCTAssertEqual(client.take(#"{"id":\#(try id(of: again)),"result":{}}"#).events, [.notice("Codex took /goal")])
        let active = #"{"method":"thread/goal/updated","params":{"threadId":"t","goal":{"objective":"Ship M1","status":"active"}}}"#
        XCTAssertEqual(client.take(active).events, [])
        let met = #"{"method":"thread/goal/updated","params":{"threadId":"t","goal":{"objective":"Ship M1","status":"complete"}}}"#
        XCTAssertEqual(client.take(met).events, [.goalMet("Ship M1")])
        XCTAssertEqual(client.take(met).events, [], "once")
        let other = #"{"method":"thread/goal/updated","params":{"threadId":"other","goal":{"objective":"X","status":"complete"}}}"#
        XCTAssertEqual(client.take(other).events, [], "a subagent's thread's goal isn't the session's")
        // Nor is its compaction, as it begins and ends.
        for line in [#"{"method":"item/started","params":{"threadId":"sub","item":{"type":"contextCompaction","id":"k"}}}"#,
                     #"{"method":"thread/compacted","params":{"threadId":"sub","turnId":"u"}}"#] {
            XCTAssertEqual(client.take(line).events, [], "a subagent's compaction isn't the session's")
        }
        XCTAssertEqual(client.take(#"{"method":"item/started","params":{"threadId":"t","item":{"type":"contextCompaction","id":"k"}}}"#).events, [.compacting])
    }

    /// A thread that can't be started ends the turn waiting on it.
    func testAThreadThatFailsEndsTheTurn() {
        var client = CodexClient(settings: .init(folder: "/w", approvalPolicy: "never", sandbox: "workspace-write", model: "", effort: ""))
        _ = client.open(resume: "")
        _ = client.turn("hi")
        let failed = client.take(#"{"id":2,"error":{"code":-1,"message":"not signed in"}}"#)
        XCTAssertEqual(failed.events, [.notice("Codex: not signed in"), .turnEnded(error: "Codex: not signed in", interrupted: false)])
    }

    /// A fork: `thread/fork` of the thread (through a turn for a branch),
    /// and the copy's id is the session's once it comes, never the thread
    /// forked from.
    func testAForkIsAThreadForkWhoseCopyIsTheSession() {
        var client = CodexClient(settings: .init(folder: "/w", approvalPolicy: "never", sandbox: "workspace-write", model: "", effort: ""))
        let opening = client.open(resume: "t0", fork: true, at: "turn-3")
        XCTAssertEqual(opening.count, 3)
        XCTAssertTrue(opening[2].contains(#""method":"thread/fork""#), opening[2])
        XCTAssertTrue(opening[2].contains(#""threadId":"t0""#) && opening[2].contains(#""lastTurnId":"turn-3""#), opening[2])
        XCTAssertTrue(opening[2].contains(#""excludeTurns":true"#), opening[2])
        XCTAssertEqual(client.turn("hi"), [], "no copy yet")
        let forked = client.take(#"{"id":2,"result":{"thread":{"id":"fork-1"}}}"#)
        XCTAssertEqual(forked.events, [.session("fork-1")])
        XCTAssertTrue(forked.lines[0].contains(#""threadId":"fork-1""#), "the turn on the copy")
        var whole = CodexClient(settings: .init(folder: "/w", approvalPolicy: "never", sandbox: "workspace-write", model: "", effort: ""))
        XCTAssertFalse(whole.open(resume: "t0", fork: true)[2].contains("lastTurnId"), "a fork from its end")
    }
}
