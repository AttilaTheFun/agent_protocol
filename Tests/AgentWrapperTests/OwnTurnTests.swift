// A turn Claude Code begins itself, with nothing sent to it (a command it
// ran in the background ended, its task notification taken as a turn; a
// goal's next step): busy from its init (or its first block, whichever
// comes first), its blocks and tools told as a sent turn's are, idle at its
// result. A message sent meanwhile waits for its end and is a turn of its
// own: idle told between them.

import AgentProtocol
import AgentWrapper
import XCTest

final class OwnTurnTests: XCTestCase {
    /// A stand-in that answers the first message, then, a moment later,
    /// begins a turn of its own (its init, a Bash call and its result, its
    /// words, its result), as Claude Code does when a command it ran in the
    /// background ends; each message after is answered with "echo: …". It
    /// says its init before each turn, as Claude Code does, and nothing at
    /// its start.
    static let script = #"""
    import json, sys, time
    def say(line):
        print(json.dumps(line), flush=True)
    def init():
        say({"type": "system", "subtype": "init", "session_id": "own-session", "model": "own-model"})
    turn = 0
    for line in sys.stdin:
        message = json.loads(line)
        if message.get("type") != "user":
            continue
        words = message["message"]["content"]
        turn += 1
        init()
        say({"type": "assistant", "message": {"id": "msg-%d" % turn, "content": [{"type": "text", "text": "echo: " + words}]}})
        say({"type": "result", "subtype": "success", "is_error": False, "result": "echo: " + words})
        if turn == 1:
            time.sleep(0.3)
            init()
            say({"type": "stream_event", "event": {"type": "content_block_start", "index": 0,
                 "content_block": {"type": "thinking", "thinking": ""}}, "parent_tool_use_id": None})
            say({"type": "stream_event", "event": {"type": "content_block_start", "index": 1,
                 "content_block": {"type": "tool_use", "id": "toolu_own", "name": "mcp__nimbus__exec", "input": {}}}, "parent_tool_use_id": None})
            say({"type": "assistant", "message": {"id": "msg-own", "content": [
                {"type": "tool_use", "id": "toolu_own", "name": "mcp__nimbus__exec", "input": {"command": "make"}}]}})
            time.sleep(0.6)
            say({"type": "user", "message": {"content": [{"type": "tool_result", "tool_use_id": "toolu_own", "content": "built"}]}})
            say({"type": "stream_event", "event": {"type": "content_block_start", "index": 0,
                 "content_block": {"type": "text", "text": ""}}, "parent_tool_use_id": None})
            say({"type": "assistant", "message": {"id": "msg-own-2", "content": [{"type": "text", "text": "The background build ended."}]}})
            say({"type": "result", "subtype": "success", "is_error": False, "result": "The background build ended."})
    """#

    static let path = FakeClaude.write(script)

    /// A state in a few words (PartialMessageTests.said).
    static func said(_ state: AgentProtocol_V1_EphemeralState) -> String { PartialMessageTests.said(state) }

    func testATurnClaudeBeginsItselfIsBusyAndAMessageSentMeanwhileWaitsForItsEnd() async throws {
        var spec = AgentProtocol_V1_AgentSpec()
        spec.harness = "claude"
        spec.workingDirectory = FileManager.default.temporaryDirectory.path
        var agent = AgentProtocol_V1_AgentID()
        agent.uuid = "own-turn"
        agent.dispatcherURL = "http://dispatcher"
        let core = AgentCore(agent: agent, spec: spec, launch: HarnessLaunch(executable: Self.path, arguments: []))
        let watching = await core.attach()
        try await core.start()
        let watch = Task {
            var said: [String] = []
            var idles = 0
            for await output in watching.changes {
                guard case .state(let state) = output else { continue }
                let words = Self.said(state)
                if words != said.last { said.append(words) }
                if !state.busy, said.count > 1 {
                    idles += 1
                    // The first turn's end, the own turn's, the waiting message's.
                    if idles == 3 { break }
                }
            }
            return said
        }
        await core.send(id: "m1", text: "first")
        // Sent while the own turn runs (it begins 0.3 s after the first
        // turn's end, and its tool runs 0.6 s): it waits.
        var waited = false
        for _ in 0..<100 {
            try await Task.sleep(for: .milliseconds(20))
            let state = await core.state
            if state.busy, state.tools.contains(where: { $0.name == "mcp__nimbus__exec" }) {
                waited = await core.send(id: "m2", text: "second")
                break
            }
        }
        XCTAssertTrue(waited, "a message sent during the agent's own turn waits for its end")
        let timeout = Task {
            try await Task.sleep(for: .seconds(10))
            watch.cancel()
        }
        let states = await watch.value
        timeout.cancel()
        await core.stop(grace: .milliseconds(200))
        XCTAssertEqual(states, ["busy", "idle", "busy", "thinking", "tool mcp__nimbus__exec", "tool mcp__nimbus__exec: make", "busy",
                                "responding", "idle", "busy", "idle"],
                       "the own turn busy with its tool, its end told, then the message that waited as a turn of its own")
        let rows = await core.entries
        XCTAssertEqual(rows.filter { $0.role == .user }.map(\.text), ["first", "second"])
        XCTAssertTrue(rows.contains { $0.text == "echo: second" }, "the waiting message answered: \(rows.map(\.text))")
    }

    /// An init said at the harness's start, before anything was sent, is
    /// no turn (a stand-in's, or a harness that says it early).
    func testAnInitBeforeAnyTurnIsNoTurn() async throws {
        var spec = AgentProtocol_V1_AgentSpec()
        spec.harness = "claude"
        spec.workingDirectory = FileManager.default.temporaryDirectory.path
        var agent = AgentProtocol_V1_AgentID()
        agent.uuid = "early-init"
        agent.dispatcherURL = "http://dispatcher"
        let core = AgentCore(agent: agent, spec: spec, launch: HarnessLaunch(executable: FakeClaude.path, arguments: []))
        try await core.start()
        for _ in 0..<50 where await core.sessionID.isEmpty { try await Task.sleep(for: .milliseconds(20)) }
        let state = await core.state
        let session = await core.sessionID
        XCTAssertEqual(session, "fake-session")
        XCTAssertFalse(state.busy, "its init at the start is no turn")
        await core.stop(grace: .milliseconds(200))
    }
}
