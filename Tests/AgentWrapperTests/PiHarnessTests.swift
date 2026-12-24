// The pi harness: how it is started (HarnessLaunch.pi), the MCP extension it is
// given, its program's variable, and the wrapper's side of pi's rpc protocol
// (PiClient) played against FakePi.

import AgentProtocol
@testable import AgentWrapper
import Foundation
import XCTest

final class PiHarnessTests: XCTestCase {
    func spec(resume: String = "", fork: Bool = false, at: String = "", model: String = "", effort: String = "") -> AgentProtocol_V1_AgentSpec {
        var spec = AgentProtocol_V1_AgentSpec()
        spec.harness = "pi"
        spec.resumeSessionID = resume
        spec.forkSession = fork
        spec.forkAt = at
        spec.model = model
        spec.effort = effort
        return spec
    }

    /// The value `flag` names on an argument list, if it is there.
    func argument(_ flag: String, in arguments: [String], nth: Int = 0) -> String? {
        var seen = 0
        for (at, value) in arguments.enumerated() where value == flag && at + 1 < arguments.count {
            if seen == nth { return arguments[at + 1] }
            seen += 1
        }
        return nil
    }

    static func settings() -> PiClient.Settings { .init(model: "", effort: "") }

    /// A program that only says its version, as `pi --version` does before
    /// anything else: a stand-in for a pi too old to drive.
    func versionOnly(_ version: String) throws -> String {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("pi-\(version)-\(UUID().uuidString.prefix(8)).sh")
        try Data("#!/bin/sh\necho \(version)\n".utf8).write(to: file)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
        return file.path
    }

    /// A pi older than the floor was driven against: its rpc doesn't carry
    /// everything the wrapper uses, so it is refused before anything opens,
    /// with the floor said.
    func testAPiOlderThanTheFloorIsRefusedWithIt() throws {
        let old = try versionOnly("1.3.9")
        defer { try? FileManager.default.removeItem(atPath: old) }
        XCTAssertThrowsError(try HarnessLaunch.pi(spec(), program: old)) { error in
            let problem = error as? HarnessLaunch.Problem
            guard case .notDriven(let why) = problem else { return XCTFail("refused with why: \(String(describing: error))") }
            XCTAssertTrue(why.contains("1.3.9"), why)
            XCTAssertTrue(why.contains(HarnessLaunch.piSettlesTurn), "the floor is named: \(why)")
        }
        XCTAssertEqual(HarnessLaunch.piSettlesTurn, "1.4.0", "the version this is written against")
        XCTAssertFalse(HarnessLaunch.isOlder([1, 4, 0], than: HarnessLaunch.piSettlesTurnNumbers), "the floor itself passes")
        XCTAssertTrue(HarnessLaunch.isOlder([0, 99, 0], than: HarnessLaunch.piSettlesTurnNumbers), "0.99.0 carries the rpc but was never driven")
        XCTAssertTrue(HarnessLaunch.isOlder([1, 3, 9], than: HarnessLaunch.piSettlesTurnNumbers), "place by place, not as strings")
    }

    /// A program that never answers is given `versionTimeout` and then
    /// terminated: no version, rather than a launch that waits on it forever.
    func testAProgramThatNeverAnswersIsTerminated() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("pi-silent-\(UUID().uuidString.prefix(8)).sh")
        try Data("#!/bin/sh\nexec sleep 30\n".utf8).write(to: file)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
        defer { try? FileManager.default.removeItem(atPath: file.path) }
        let began = Date()
        XCTAssertNil(HarnessLaunch.version(of: file.path), "it said no version, so the launch is refused")
        XCTAssertLessThan(Date().timeIntervalSince(began), 10, "it waited the timeout, not the program")
    }

    /// One new enough is launched as before.
    func testAPiThatSettlesATurnIsLaunched() throws {
        let launch = try HarnessLaunch.pi(spec(), program: FakePi.path)
        XCTAssertEqual(Array(launch.arguments[0...1]), ["--mode", "rpc"])
        XCTAssertEqual(label(of: FakePi.path), "1.4.0", "the stand-in answers `--version`")
    }

    /// What `program --version` says, trimmed: the version a launch reads.
    func label(of program: String) -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: program)
        process.arguments = ["--version"]
        let output = Pipe()
        process.standardOutput = output
        try? process.run()
        let said = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return String(decoding: said, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func testANewSessionOpensOneByIdAndAResumedOneTheSameWay() throws {
        let launch = try HarnessLaunch.pi(spec(), program: FakePi.path)
        XCTAssertEqual(launch.executable, FakePi.path)
        XCTAssertEqual(Array(launch.arguments[0...1]), ["--mode", "rpc"])
        XCTAssertNil(argument("--fork", in: launch.arguments), "a new session forks nothing")
        let id = try XCTUnwrap(argument("--session-id", in: launch.arguments))
        XCTAssertNotNil(UUID(uuidString: id), "a new session is named by us, and a session's id is one pi takes")
        XCTAssertEqual(id, id.lowercased())

        let resumed = try HarnessLaunch.pi(spec(resume: "s1"), program: FakePi.path)
        XCTAssertEqual(argument("--session-id", in: resumed.arguments), "s1", "--session-id opens it or creates it")
        XCTAssertNil(argument("--fork", in: resumed.arguments))
        XCTAssertEqual(resumed.environment, ["VISOR_APPROVALS": "1"],
                       "manual mode's gate is all the environment carries, and it is what the extension reads")
    }

    func testAForkOfTheWholeSessionIsTheLaunchFlag() throws {
        let whole = try HarnessLaunch.pi(spec(resume: "s1", fork: true), program: FakePi.path)
        XCTAssertEqual(argument("--fork", in: whole.arguments), "s1", "a whole session is copied by the flag")
        let copy = try XCTUnwrap(argument("--session-id", in: whole.arguments))
        XCTAssertNotNil(UUID(uuidString: copy), "the copy is named by us")
        XCTAssertNotEqual(copy, "s1")
    }

    /// A fork from a point opens the session forked from and asks pi for the
    /// branch, and pi can decline it then: the agent would run on in the
    /// conversation it was meant to copy. Refused before pi opens anything.
    func testAForkFromAPointIsRefusedWithWhy() throws {
        let refused = spec(resume: "s1", fork: true, at: "e4")
        XCTAssertThrowsError(try HarnessLaunch.pi(refused, program: FakePi.path)) { error in
            XCTAssertEqual(error as? HarnessLaunch.Problem,
                           .notDriven("a pi fork from a point isn't driven yet: fork the whole session, or resume it"))
        }
        XCTAssertThrowsError(try HarnessLaunch.for(refused, piProgram: FakePi.path), "the job's own way in refuses it too")
    }

    func testTheModelAndTheEffortAreFlagsAndTheLevelsArePis() throws {
        let launch = try HarnessLaunch.pi(spec(model: "z-ai/glm-5", effort: "high"), program: FakePi.path)
        XCTAssertEqual(argument("--model", in: launch.arguments), "z-ai/glm-5")
        XCTAssertEqual(argument("--thinking", in: launch.arguments), "high")
        let unknown = try HarnessLaunch.pi(spec(effort: "turbo"), program: FakePi.path)
        XCTAssertNil(argument("--thinking", in: unknown.arguments), "a level pi doesn't take would stop it from starting")
        XCTAssertTrue(HarnessLaunch.piEfforts.contains("off"))
        XCTAssertTrue(HarnessLaunch.piEfforts.contains("max"))
    }

    func testTheMCPExtensionIsWrittenWhereItIsPassedAndRemovedAfterwards() throws {
        let mcp = HarnessLaunch.MCP(command: "/opt/wrapper path/agent-wrapper", socket: "/tmp/agent-mcp-x/mcp.sock")
        let launch = try HarnessLaunch.pi(spec(), program: FakePi.path, mcp: mcp)
        XCTAssertEqual(argument("-e", in: launch.arguments), "builtin:mcp",
                       "the built-in MCP support is asked for by name, before the extension: a settings file with -builtin:mcp would leave the registration unconnected")
        let file = try XCTUnwrap(argument("-e", in: launch.arguments, nth: 1), "the extension is loaded with -e")
        defer { HarnessLaunch.removePiExtension() }
        XCTAssertEqual(launch.environment["AGENT_MCP_SOCKET"], mcp.socket)
        let folder = (file as NSString).deletingLastPathComponent
        XCTAssertTrue((folder as NSString).lastPathComponent.hasPrefix("agent-wrapper-"),
                      "a folder of this wrapper process's own, new each write")
        let second = try XCTUnwrap(argument("-e", in: HarnessLaunch.pi(spec(), program: FakePi.path, mcp: mcp).arguments, nth: 1))
        XCTAssertNotEqual((second as NSString).deletingLastPathComponent, folder, "a folder already there is never written into")
        let attributes = try FileManager.default.attributesOfItem(atPath: file)
        XCTAssertEqual(attributes[.posixPermissions] as? Int, 0o600, "the extension is this wrapper's alone")
        let folderAttributes = try FileManager.default.attributesOfItem(atPath: folder)
        XCTAssertEqual(folderAttributes[.posixPermissions] as? Int, 0o700)

        let text = try String(contentsOfFile: file, encoding: .utf8)
        XCTAssertTrue(text.contains(#"pi.registerMcpServer("visor", {"#))
        XCTAssertTrue(text.contains(#"command: "/opt/wrapper path/agent-wrapper""#), "the wrapper's own path, escaped")
        XCTAssertTrue(text.contains(#"args: ["mcp"]"#), "agent-wrapper mcp, the wrapper's MCP server")
        XCTAssertTrue(text.contains(#"env: { AGENT_MCP_SOCKET: "/tmp/agent-mcp-x/mcp.sock" }"#))
        XCTAssertFalse(text.contains("import"), "nothing to resolve from a temporary folder")

        HarnessLaunch.removePiExtension()
        XCTAssertFalse(FileManager.default.fileExists(atPath: file), "gone as the wrapper ends")
        XCTAssertFalse(FileManager.default.fileExists(atPath: (second as NSString).deletingLastPathComponent),
                       "every folder it wrote is gone")
    }

    /// The gate is in pi's environment: on when the agent asks before acting,
    /// and absent when it skips permissions — the same extension file loads
    /// either way, and without the variable it registers no handler at all.
    func testTheGateIsOnInManualModeAndOffWhenPermissionsAreSkipped() throws {
        let mcp = HarnessLaunch.MCP(command: "/opt/wrapper/agent-wrapper", socket: "/tmp/agent-mcp-gate/mcp.sock")
        defer { HarnessLaunch.removePiExtension() }
        let manual = try HarnessLaunch.pi(spec(), program: FakePi.path, mcp: mcp)
        XCTAssertEqual(manual.environment["VISOR_APPROVALS"], "1", "manual mode: the driver is asked before a tool")
        XCTAssertNotNil(argument("-e", in: manual.arguments, nth: 1), "and the file that asks is loaded")
        var skipping = spec()
        skipping.skipPermissions = true
        let auto = try HarnessLaunch.pi(skipping, program: FakePi.path, mcp: mcp)
        XCTAssertNil(auto.environment["VISOR_APPROVALS"], "auto mode has no prompts to offer: the same file, no gate")
        XCTAssertNotNil(argument("-e", in: auto.arguments, nth: 1), "the MCP server is still registered in auto mode")
        let withoutMCP = try HarnessLaunch.pi(spec(), program: FakePi.path)
        XCTAssertEqual(withoutMCP.environment["VISOR_APPROVALS"], "1",
                       "the environment is the spec's to say, extension or no extension")
    }

    /// The generated gate, played by node (the runtime pi itself runs under):
    /// the read-only builtins never ask, every other tool does, a no blocks the
    /// call with pi's reason, a dialog that fails blocks too (fail closed), and
    /// without `VISOR_APPROVALS=1` no handler is registered at all.
    func testTheGeneratedGateAsksForEverythingButTheReadOnlyTools() throws {
        guard let node = HarnessLaunch.locate("node", path: ProcessInfo.processInfo.environment["PATH"]) else {
            throw XCTSkip("node isn't installed: the generated extension can't be played")
        }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("pi-gate-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(atPath: folder.path, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let text = HarnessLaunch.piExtension(command: "/opt/wrapper/agent-wrapper", socket: "/tmp/x/mcp.sock")
        XCTAssertTrue(text.contains(HarnessLaunch.piApprovalTitle),
                      "the title the wrapper reads the tool's name back out of is the title the gate asks with")
        try Data(text.utf8).write(to: folder.appendingPathComponent("extension.mjs"))
        try Data(Self.gatePlayer.utf8).write(to: folder.appendingPathComponent("play.mjs"))
        func play(_ answer: String, gate: Bool = true) throws -> [String: Any] {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: node)
            process.arguments = ["play.mjs", answer]
            process.currentDirectoryURL = folder
            var environment = ["PATH": "/usr/bin:/bin:/usr/local/bin", "HOME": NSTemporaryDirectory()]
            if gate { environment["VISOR_APPROVALS"] = "1" }
            process.environment = environment
            let said = Pipe()
            process.standardOutput = said
            process.standardError = Pipe()
            try process.run()
            let data = said.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            let object = try JSONSerialization.jsonObject(with: data) as? [String: Any]
            return try XCTUnwrap(object, "node said \(String(decoding: data, as: UTF8.self))")
        }
        func blocked(_ played: [String: Any], _ tool: String) -> Bool {
            ((played[tool] as? [String: Any])?["block"] as? Bool) == true
                && (played[tool] as? [String: Any])?["reason"] as? String == "Denied by the user"
        }

        let denied = try play("deny")
        XCTAssertEqual(denied["servers"] as? [String], ["visor"], "the MCP server is registered whether the gate is on or not")
        XCTAssertEqual(denied["gate"] as? Bool, true, "VISOR_APPROVALS=1: the tool_call handler is registered")
        for tool in ["read", "ls", "grep", "find"] {
            XCTAssertTrue(denied[tool] is NSNull, "\(tool) is read-only: it never asks")
        }
        for tool in ["bash", "edit", "write", "mcp"] {
            XCTAssertTrue(blocked(denied, tool), "\(tool) asks, and a no blocks it: \(String(describing: denied[tool]))")
        }
        let asked = denied["confirms"] as? [[String]] ?? []
        XCTAssertEqual(asked.map { $0[0] },
                       ["Visor: allow bash?", "Visor: allow edit?", "Visor: allow write?", "Visor: allow mcp__visor__approve?"],
                       "the title names the tool, and is the one the wrapper parses")
        XCTAssertEqual(asked.map { $0[1] }, ["rm -rf build", "/work/A.swift", "/work/B.swift", "rm"],
                       "the message is the command or file the call is about")

        let allowed = try play("allow")
        for tool in ["bash", "edit", "write", "mcp"] {
            XCTAssertTrue(allowed[tool] is NSNull, "\(tool) was allowed: the call isn't blocked")
        }
        XCTAssertEqual((allowed["confirms"] as? [[String]])?.count, 4, "it asked all the same")

        let failed = try play("throw")
        XCTAssertTrue(blocked(failed, "bash"), "a dialog that can't be answered blocks the call: the gate fails closed")
        XCTAssertTrue(blocked(failed, "mcp"), "every tool that isn't read-only")

        let off = try play("deny", gate: false)
        XCTAssertEqual(off["gate"] as? Bool, false, "without VISOR_APPROVALS the same file registers no gate")
        XCTAssertEqual(off["servers"] as? [String], ["visor"], "but still the MCP server")
        XCTAssertEqual(off["read"] as? String, "no handler")
        XCTAssertEqual(off["bash"] as? String, "no handler")
        XCTAssertEqual((off["confirms"] as? [[String]])?.count, 0, "nothing asked")
    }

    /// What the generated extension is played against: a fake `pi`, and a
    /// `ctx.ui.confirm` answering as the run says. Its one output line is the
    /// JSON the test reads.
    static let gatePlayer = #"""
    import extension from "./extension.mjs";

    const mode = process.argv[2] || "deny";
    const confirms = [];
    const handlers = {};
    const servers = [];
    const pi = {
      registerMcpServer(name) { servers.push(name); },
      on(event, handler) { handlers[event] = handler; },
    };
    extension(pi);

    const ctx = {
      ui: {
        async confirm(title, message) {
          confirms.push([title, message]);
          if (mode === "throw") throw new Error("no ui");
          return mode === "allow";
        },
      },
    };

    async function call(toolName, input) {
      if (!handlers.tool_call) return "no handler";
      const result = await handlers.tool_call({ toolName, input }, ctx);
      return result === undefined ? null : result;
    }

    const out = {
      servers,
      gate: Boolean(handlers.tool_call),
      read: await call("read", { path: "/work/a.txt" }),
      ls: await call("ls", {}),
      grep: await call("grep", { pattern: "x" }),
      find: await call("find", { path: "/work" }),
      bash: await call("bash", { command: "rm -rf build" }),
      edit: await call("edit", { file_path: "/work/A.swift" }),
      write: await call("write", { path: "/work/B.swift" }),
      mcp: await call("mcp__visor__approve", { tool_name: "rm" }),
      confirms,
    };
    console.log(JSON.stringify(out));
    """#

    func testTheWrappersOwnProgramVariableReachesTheLaunch() throws {
        let pi = try HarnessLaunch.for(spec(), piProgram: FakePi.path)
        XCTAssertEqual(pi.executable, FakePi.path)
        var unknown = spec()
        unknown.harness = "pi-two"
        XCTAssertThrowsError(try HarnessLaunch.for(unknown, piProgram: FakePi.path)) { error in
            XCTAssertEqual(error as? HarnessLaunch.Problem, .unsupported("pi-two"))
        }
    }

    func testARunnersEnvironmentNamesThePisProgram() throws {
        let options = try WrapperOptions(arguments: ["--agent", "u1", "--dispatcher", "http://d"],
                                         environment: ["AGENT_WRAPPER_PI": "/opt/fake-pi"])
        XCTAssertEqual(options.piProgram, "/opt/fake-pi")
        XCTAssertNil(options.codexProgram)
        let none = try WrapperOptions(arguments: ["--agent", "u1", "--dispatcher", "http://d"], environment: [:])
        XCTAssertNil(none.piProgram, "unset is no stand-in")
        XCTAssertTrue(WrapperOptions.usage.contains("claude|codex|pi|echo"))
    }

    func testATurnSaysItsWordsItsToolAndSettles() throws {
        let script = try FakePi.script(onPrompt: [
            #"{"type":"agent_start"}"#,
            #"{"type":"message_update","assistantMessageEvent":{"type":"thinking_start","contentIndex":0}}"#,
            #"{"type":"message_update","assistantMessageEvent":{"type":"text_delta","contentIndex":0,"delta":"Hel"}}"#,
            #"{"type":"message_update","assistantMessageEvent":{"type":"text_delta","contentIndex":0,"delta":"lo"}}"#,
            #"{"type":"tool_execution_start","toolCallId":"c1","toolName":"bash","args":{"command":"ls"}}"#,
            #"{"type":"tool_execution_end","toolCallId":"c1","toolName":"bash","result":{"content":[{"type":"text","text":"a\nb"}]},"isError":false}"#,
            #"{"type":"message_end","message":{"role":"assistant","provider":"anthropic","model":"claude-sonnet-4-20250514","usage":{"totalTokens":900}}}"#,
            #"{"type":"agent_end","messages":[],"willRetry":false}"#,
            #"{"type":"message_update","assistantMessageEvent":{"type":"text_delta","contentIndex":0,"delta":" and more"}}"#,
            #"{"type":"agent_settled","aborted":false}"#,
        ])
        let played = try FakePi.play(script) { client in
            var lines = client.open()
            lines += client.prompt("list the files")
            return lines
        }
        XCTAssertEqual(played.events, [
            .session("scripted"),
            .model("anthropic/claude-sonnet-4-20250514"),
            .contextWindow(200_000),
            .thinkingLevel("medium"),
            .turnBegan,
            .thinking,
            .responding, .text("Hel"), .text("lo"),
            .toolStarted(id: "c1", name: "bash", label: "bash: ls", input: .init(json: #"{"command":"ls"}"#)),
            .toolFinished(id: "c1"),
            .output(.init(id: "result-c1", toolUseID: "c1", text: "a\nb", isError: false)),
            .model("anthropic/claude-sonnet-4-20250514"), .messageEnd(used: 900),
            .responding, .text(" and more"),
            .settled(aborted: false),
        ], "a follow-up after agent_end is the run's, and agent_settled is its end")

        let sent = played.sent
        XCTAssertEqual(sent.compactMap { $0["type"] as? String }, ["get_state", "prompt"], "the session is asked for, then the turn")
        XCTAssertEqual(sent.last?["message"] as? String, "list the files")
        XCTAssertEqual(sent.last?["id"] as? String, "2", "each command has an id its answer repeats")
    }

    func testAHandledPromptStartsNoRun() throws {
        let script = try FakePi.script(disposition: "handled")
        let played = try FakePi.play(script) { client in
            var lines = client.open()
            lines += client.prompt("/mycommand")
            return lines
        }
        XCTAssertEqual(played.events, [.session("scripted"), .model("anthropic/claude-sonnet-4-20250514"),
                                       .contextWindow(200_000), .thinkingLevel("medium"), .handled],
                       "no run began, and none will: nothing waits for a settle")
    }

    func testAModelChangeIsLiveAndTheLevelIsWhatPiTook() throws {
        let script = try FakePi.script(clampsTo: "low")
        let played = try FakePi.play(script) { client in
            var lines = client.setModel("z-ai/glm-5").lines
            lines += client.setThinkingLevel("max")
            lines += client.compact()
            return lines
        }
        XCTAssertEqual(played.events, [.model("z-ai/glm-5"), .contextWindow(200_000), .thinkingLevel("low")],
                       "the model is the one it now runs, the window that model has, and the level is the one the model takes, not the one asked for")
        XCTAssertEqual(played.sent.compactMap { $0["type"] as? String }, ["set_model", "set_thinking_level", "compact"])
        XCTAssertEqual(played.sent.first?["provider"] as? String, "z-ai", "set_model takes the provider and the id apart")
        XCTAssertEqual(played.sent.first?["modelId"] as? String, "glm-5")
        XCTAssertEqual(played.sent[1]["level"] as? String, "max")
    }

    func testAModelThatIsNotProviderAndIdIsLeftAlone() {
        var client = PiClient(settings: Self.settings())
        let (lines, notice) = client.setModel("glm-5")
        XCTAssertEqual(lines, [])
        XCTAssertEqual(notice, #"pi's model is provider/id, and "glm-5" isn't: its model is left as it is"#)
        XCTAssertEqual(client.settings.model, "", "and its model is what it was")
    }

    func testADialogIsCancelledSoAbortIsNotHeldOff() throws {
        let script = try FakePi.script(onPrompt: [
            #"{"type":"agent_start"}"#,
            #"{"type":"extension_ui_request","id":"d1","method":"confirm","title":"Allow?"}"#,
            #"{"type":"agent_end","messages":[],"willRetry":false}"#,
            #"{"type":"agent_settled","aborted":false}"#,
        ], onAbort: [#"{"type":"agent_settled","aborted":true}"#])
        let played = try FakePi.play(script) { client in
            var lines = client.open()
            lines += client.prompt("go")
            return lines
        }
        XCTAssertEqual(played.said, [#"{"cancelled":true,"id":"d1","type":"extension_ui_response"}"#],
                       "a dialog nobody here can answer is answered with a no")
        XCTAssertTrue(played.events.contains(.notice("one of pi's extensions asked a question, which the wrapper can't show: cancelled")))
        XCTAssertEqual(played.events.last, .settled(aborted: false))

        var client = PiClient(settings: Self.settings())
        XCTAssertEqual(client.abort(), [#"{"id":"1","type":"abort"}"#])
        let answer = client.take(#"{"id":"1","type":"response","command":"abort","success":true}"#)
        XCTAssertEqual(answer.events, [])
        let settled = client.take(#"{"type":"agent_settled","aborted":true}"#)
        XCTAssertEqual(settled.events, [.settled(aborted: true)])
    }

    func testAFailureIsSaid() {
        var client = PiClient(settings: Self.settings())
        XCTAssertEqual(client.open(), [#"{"id":"1","type":"get_state"}"#],
                       "a fork from a point is refused at launch, so nothing asks for one")
        let unparsed = client.take(#"{"type":"response","command":"parse","success":false,"error":"Failed to parse command"}"#)
        XCTAssertEqual(unparsed.events, [.failure("pi: Failed to parse command")])
        let stated = client.take(#"{"id":"1","type":"response","command":"get_state","success":true,"data":{"sessionId":"copy"}}"#)
        XCTAssertEqual(stated.events, [.session("copy")])
    }

    func testAToolCallsInputIsShortenedAsTheOtherHarnessesShortenTheirs() {
        var client = PiClient(settings: Self.settings())
        let contents = String(repeating: "x", count: 64 * 1024)
        let (events, _) = client.take(
            #"{"type":"tool_execution_start","toolCallId":"c1","toolName":"write","args":{"path":"/work/a.txt","contents":"\#(contents)"}}"#)
        guard case .toolStarted(_, _, _, let input)? = events.first else { return XCTFail("no tool call") }
        XCTAssertTrue(input.shortened, "a whole file write is a cut row, not a row of the file's size")
        XCTAssertLessThanOrEqual(input.json.utf8.count, TranscriptDetail.inputLimit)
        XCTAssertTrue(input.json.contains("/work/a.txt"), "what the call is about survives the cut")

        let small = client.take(#"{"type":"tool_execution_start","toolCallId":"c2","toolName":"bash","args":{"command":"ls"}}"#)
        XCTAssertEqual(small.events,
                       [.toolStarted(id: "c2", name: "bash", label: "bash: ls", input: .init(json: #"{"command":"ls"}"#))],
                       "a call that fits is whole")
    }

}
