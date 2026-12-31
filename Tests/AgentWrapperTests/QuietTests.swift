// A turn whose harness writes nothing (EphemeralState.quiet_since): said
// once that has lasted, taken back at its next line, and never while a tool
// runs, while the context is compacted, while it waits for the person or
// between turns.

import AgentProtocol
import AgentWrapper
import XCTest

final class QuietTests: XCTestCase {
    /// Does what each turn's words say, writes nothing for 1.2 s, and ends
    /// the turn.
    static let script = #"""
    import json, sys, time
    def say(line):
        print(json.dumps(line), flush=True)
    say({"type": "system", "subtype": "init", "session_id": "quiet", "model": "m"})
    for line in sys.stdin:
        words = json.dumps(json.loads(line))
        if "tool" in words:
            say({"type": "assistant", "message": {"id": "msg", "content": [{"type": "tool_use", "id": "t1", "name": "Bash", "input": {"command": "sleep 1"}}]}})
        elif "compact" in words:
            say({"type": "system", "subtype": "status", "status": "compacting"})
        steps = 8 if "talks" in words else 1
        for step in range(steps):
            time.sleep(1.2 / steps)
            say({"type": "stream_event", "event": {"type": "content_block_delta", "index": 0, "delta": {"type": "thinking_delta", "thinking": "."}}})
        say({"type": "result", "subtype": "success", "is_error": False, "result": "done"})
    """#

    /// The states of a turn of `words`, quiet after 0.4 s: "busy", "quiet"
    /// or "idle", each change once; and how far off the time said was.
    private func states(of words: String, asks relay: MCPRelay? = nil, answeredAfter answer: Duration? = nil) async throws -> (said: [String], since: Double?) {
        let program = FakeClaude.write(Self.script)
        defer { try? FileManager.default.removeItem(atPath: program) }
        var spec = AgentProtocol_V1_AgentSpec()
        spec.harness = "claude"
        spec.workingDirectory = FileManager.default.temporaryDirectory.path
        var agent = AgentProtocol_V1_AgentID()
        agent.uuid = "quiet"
        agent.dispatcherURL = "http://dispatcher"
        let core = AgentCore(agent: agent, spec: spec, launch: HarnessLaunch(executable: program, arguments: []), approvals: relay, quietAfter: .milliseconds(400))
        let watching = await core.attach()
        try await core.start()
        // Between turns for longer than that: nothing to say.
        try await Task.sleep(for: .milliseconds(700))
        let sent = Date().timeIntervalSince1970
        await core.send(id: "m1", text: words)
        await relay?.ask(id: "ask", tool: "Bash", summary: "ls", inputJSON: "{}", toolUseID: "") { _ in }
        if let relay, let answer {
            Task {
                try? await Task.sleep(for: answer)
                await relay.withdraw(asked: "ask")
            }
        }
        let watch = Task {
            var said: [String] = [], since: Double?
            for await output in watching.changes {
                guard case .state(let state) = output else { continue }
                if state.quietSince > 0 { since = Double(state.quietSince) / 1000 - sent }
                let word = !state.busy ? "idle" : state.quietSince > 0 ? "quiet" : "busy"
                if word != said.last { said.append(word) }
                if said.count > 1, word == "idle", said.contains("busy") { break }
            }
            return (said, since)
        }
        let timeout = Task {
            try await Task.sleep(for: .seconds(10))
            watch.cancel()
        }
        let result = await watch.value
        timeout.cancel()
        await core.stop(grace: .milliseconds(200))
        return result
    }

    func testATurnWithNoLineIsSaidQuietUntilTheNext() async throws {
        let (said, since) = try await states(of: "think")
        XCTAssertEqual(said.drop { $0 == "idle" }, ["busy", "quiet", "busy", "idle"])
        XCTAssertEqual(try XCTUnwrap(since), 0, accuracy: 0.3, "since the turn was given")
    }

    func testAHarnessThatWritesIsNeverQuiet() async throws {
        let (said, _) = try await states(of: "talks")
        XCTAssertEqual(said.drop { $0 == "idle" }, ["busy", "idle"])
    }

    /// An approval or a question that waits, with no tool under way.
    func testWhatWaitsForThePersonIsNotQuiet() async throws {
        let relay = MCPRelay(hasDriver: true, asksPermission: true)
        let (said, _) = try await states(of: "think", asks: relay)
        XCTAssertEqual(said.drop { $0 == "idle" }, ["busy", "idle"])
    }

    /// Once it is answered the silence is the agent's, from then.
    func testQuietCountsFromTheAnswer() async throws {
        let relay = MCPRelay(hasDriver: true, asksPermission: true)
        let (said, since) = try await states(of: "think", asks: relay, answeredAfter: .milliseconds(500))
        XCTAssertEqual(said.drop { $0 == "idle" }, ["busy", "quiet", "busy", "idle"])
        XCTAssertEqual(try XCTUnwrap(since), 0.5, accuracy: 0.25, "since the answer")
    }

    func testAToolOrACompactionExplainsIt() async throws {
        for words in ["tool", "compact"] {
            let (said, _) = try await states(of: words)
            XCTAssertEqual(said.drop { $0 == "idle" }, ["busy", "idle"], words)
        }
    }
}
