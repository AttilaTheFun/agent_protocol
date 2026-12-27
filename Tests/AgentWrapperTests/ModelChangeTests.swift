// A model change taken live (DriverMessage.model, AgentCore.changeModel):
// Claude is sent a `set_model` control request and its model is told once
// it has answered, the same harness carrying on (no restart); one it
// refuses changes nothing, and is told with why. Codex takes the model and effort on its next
// `turn/start`. Claude's effort is kept for a later launch only.

import AgentProtocol
import AgentWrapper
import XCTest

final class ModelChangeTests: XCTestCase {
    /// A stand-in for Claude Code that takes `set_model` as it does: a
    /// control response of the same id, and its init says the model from
    /// then on. "bad-model" is refused with an error. Each line it is sent
    /// is kept in the file its first argument names; its pid is in each
    /// reply, so a restart would show.
    static let script = #"""
    import json, os, sys
    record = open(sys.argv[1], "a")
    model = "claude-first"
    def say(line):
        print(json.dumps(line), flush=True)
    for line in sys.stdin:
        record.write(line)
        record.flush()
        message = json.loads(line)
        if message.get("type") == "control_request":
            request = message["request"]
            if request.get("subtype") == "set_model":
                if request.get("model") == "bad-model":
                    say({"type": "control_response", "response": {"subtype": "error", "request_id": message["request_id"], "error": "no such model"}})
                else:
                    model = request["model"]
                    say({"type": "control_response", "response": {"subtype": "success", "request_id": message["request_id"]}})
            continue
        words = message["message"]["content"]
        say({"type": "system", "subtype": "init", "session_id": "model-session", "model": model})
        say({"type": "assistant", "message": {"id": "msg-" + words, "content": [{"type": "text", "text": "%s (pid %d): %s" % (model, os.getpid(), words)}]}})
        say({"type": "result", "subtype": "success", "is_error": False, "result": words})
    """#

    static let path = FakeClaude.write(script)

    func core(record: URL) -> AgentCore {
        var spec = AgentProtocol_V1_AgentSpec()
        spec.harness = "claude"
        spec.workingDirectory = FileManager.default.temporaryDirectory.path
        spec.effort = "high"
        var agent = AgentProtocol_V1_AgentID()
        agent.uuid = "model-change"
        agent.dispatcherURL = "http://dispatcher"
        return AgentCore(agent: agent, spec: spec, launch: HarnessLaunch(executable: Self.path, arguments: [record.path]))
    }

    /// `core`'s reply to `text`, once it is idle again.
    func reply(_ core: AgentCore, _ id: String, _ text: String) async throws -> String {
        await core.send(id: id, text: text)
        for _ in 0..<250 {
            if let row = await core.entries.last(where: { $0.role != .user && $0.text.hasSuffix(": " + text) }), !(await core.state.busy) {
                return row.text
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTFail("no reply to \(text)")
        return ""
    }

    func testClaudesModelChangesLiveWithNoRestart() async throws {
        let record = FileManager.default.temporaryDirectory.appendingPathComponent("model-\(UUID().uuidString.prefix(8)).jsonl")
        defer { try? FileManager.default.removeItem(at: record) }
        let core = core(record: record)
        try await core.start()
        let first = try await reply(core, "m1", "one")
        XCTAssertTrue(first.hasPrefix("claude-first"), first)
        let model = await core.state.model
        XCTAssertEqual(model, "claude-first")

        let sent = await core.changeModel("claude-second", effort: "")
        XCTAssertTrue(sent)
        var told = ""
        for _ in 0..<100 where told != "claude-second" {
            try await Task.sleep(for: .milliseconds(20))
            told = await core.state.model
        }
        XCTAssertEqual(told, "claude-second", "told once Claude answered")
        let second = try await reply(core, "m2", "two")
        XCTAssertTrue(second.hasPrefix("claude-second"), second)
        let pid = { (text: String) in text.split(separator: "(").last?.split(separator: ")").first.map(String.init) }
        XCTAssertEqual(pid(first), pid(second), "the same harness: no restart")

        let lines = try String(contentsOf: record, encoding: .utf8).split(separator: "\n").compactMap {
            (try? JSONSerialization.jsonObject(with: Data($0.utf8))) as? [String: Any]
        }
        let change = try XCTUnwrap(lines.first { $0["type"] as? String == "control_request" })
        XCTAssertEqual(change["request"] as? [String: String], ["subtype": "set_model", "model": "claude-second"])

        // The one it has, asked for again: sent again.
        let again = await core.changeModel("claude-second", effort: "")
        XCTAssertTrue(again)

        // One Claude refuses: nothing changes, and it is told with why.
        let changes = await core.attach().changes
        await core.changeModel("bad-model", effort: "")
        let refused = await withTaskGroup(of: WrapperOutput?.self) { group in
            group.addTask {
                for await change in changes { if case .modelRefused = change { return change } }
                return nil
            }
            group.addTask {
                try? await Task.sleep(for: .seconds(10))
                return nil
            }
            defer { group.cancelAll() }
            return await group.next() ?? nil
        }
        XCTAssertEqual(refused, .modelRefused("bad-model", reason: "no such model"))
        let still = await core.state.model
        XCTAssertEqual(still, "claude-second")
        let third = try await reply(core, "m3", "three")
        XCTAssertTrue(third.hasPrefix("claude-second"), third)

        // Its effort is a launch option: kept for a later launch, nothing sent.
        let before = try String(contentsOf: record, encoding: .utf8).split(separator: "\n").count
        await core.changeModel("", effort: "low")
        let effort = await core.effort
        XCTAssertEqual(effort, "low")
        let after = try String(contentsOf: record, encoding: .utf8).split(separator: "\n").count
        XCTAssertEqual(after, before, "nothing sent for the effort")
        await core.stop(grace: .milliseconds(200))
    }
}

extension CodexHarnessTests {
    func testCodexTakesTheModelAndEffortOnItsNextTurn() async throws {
        let run = try await run([CodexHarnessTests.turn, CodexHarnessTests.turn])
        await run.core.send(id: "m1", text: "first")
        _ = await states(of: run)
        await run.core.changeModel("gpt-next", effort: "low")
        let told = await run.core.state.model
        XCTAssertEqual(told, "gpt-next", "told at once")
        await run.core.send(id: "m2", text: "second")
        _ = await states(of: run)
        let turns = try run.sent("turn/start").compactMap { $0["params"] as? [String: Any] }
        XCTAssertEqual(turns.count, 2)
        XCTAssertEqual(turns.first?["model"] as? String, nil, "the first as the thread began")
        XCTAssertEqual(turns.first?["effort"] as? String, "high")
        XCTAssertEqual(turns.last?["model"] as? String, "gpt-next")
        XCTAssertEqual(turns.last?["effort"] as? String, "low")
        let threads = try run.sent("thread/start")
        XCTAssertEqual(threads.count, 1, "the same thread: no restart")
        await run.core.stop(grace: .milliseconds(200))
    }
}
