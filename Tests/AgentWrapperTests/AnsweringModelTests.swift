// The model a session says it runs is the one that wrote its last message,
// not only the one its turn began with: Claude Code can fall back to
// another in a turn, and answer with the chosen one again later.

import AgentProtocol
import AgentWrapper
import XCTest

final class AnsweringModelTests: XCTestCase {
    private func began(_ model: String) -> String {
        #"{"type":"system","subtype":"init","session_id":"replay-session","model":"\#(model)"}"#
    }

    private func says(_ model: String, _ words: String, subagent: Bool = false) -> String {
        #"{"type":"assistant","message":{"id":"msg_\#(words)","model":"\#(model)","role":"assistant","content":[{"type":"text","text":"\#(words)"}]},"#
            + #""session_id":"replay-session","parent_tool_use_id":\#(subagent ? #""toolu_1""# : "null")}"#
    }

    private let ended = #"{"type":"result","subtype":"success","is_error":false,"result":"Done.","session_id":"replay-session"}"#
    private let compacted = #"{"type":"system","subtype":"compact_boundary","compact_metadata":{"trigger":"auto","pre_tokens":918000,"post_tokens":15784},"session_id":"replay-session"}"#

    /// The models a session started on `model` says, each change once, to
    /// the end of a turn of `lines`.
    private func models(startedOn model: String, _ lines: [String]) async throws -> [String] {
        let recording = FileManager.default.temporaryDirectory.appendingPathComponent("answering-\(UUID().uuidString.prefix(8)).jsonl")
        try Data(lines.joined(separator: "\n").utf8).write(to: recording)
        defer { try? FileManager.default.removeItem(at: recording) }
        var spec = AgentProtocol_V1_AgentSpec()
        spec.harness = "claude"
        spec.model = model
        spec.workingDirectory = FileManager.default.temporaryDirectory.path
        var agent = AgentProtocol_V1_AgentID()
        agent.uuid = "answering"
        agent.dispatcherURL = "http://dispatcher"
        let core = AgentCore(agent: agent, spec: spec, launch: HarnessLaunch(executable: FakeClaude.replaying, arguments: [recording.path]))
        let watching = await core.attach()
        try await core.start()
        await core.send(id: "m1", text: "go")
        let watch = Task {
            var said: [String] = []
            var began = false
            for await output in watching.changes {
                guard case .state(let state) = output, began || state.busy else { continue }
                began = true
                // "replay-model" is the stand-in's own init.
                if state.model != said.last, state.model != "replay-model" { said.append(state.model) }
                if !state.busy { break }
            }
            return said
        }
        let timeout = Task {
            try await Task.sleep(for: .seconds(10))
            watch.cancel()
        }
        let said = await watch.value
        timeout.cancel()
        await core.stop(grace: .milliseconds(200))
        return said
    }

    /// Fallen back in the turn, compacted there, and the chosen one again.
    func testAFallbackIsToldAndEndsWhenTheChosenModelAnswersAgain() async throws {
        let said = try await models(startedOn: "opus", [
            began("claude-opus-5-6"), says("claude-opus-5-6", "one"), says("claude-opus-4-8", "two"), compacted,
            says("claude-opus-4-8", "three"), says("claude-opus-5-6", "four"), ended,
        ])
        XCTAssertEqual(said, ["opus", "claude-opus-5-6", "claude-opus-4-8", "claude-opus-5-6"])
    }

    /// A subagent's model, and Claude Code's own mark, are not the session's.
    func testOnlyTheAgentsOwnMessagesCount() async throws {
        let said = try await models(startedOn: "claude-opus-5-6[1m]", [
            began("claude-opus-5-6[1m]"), says("claude-haiku-5-5", "sub", subagent: true), says("<synthetic>", "mark"),
            says("claude-opus-5-6", "own"), ended,
        ])
        XCTAssertEqual(said, ["claude-opus-5-6[1m]"], "the same model, with its context's mark")
    }

    /// Changed in a turn: a message of the model before, still on its way,
    /// isn't told as a fall back to it; the next turn's is.
    func testAMessageOnItsWayThroughAChangeIsNoFallback() async throws {
        let script = FakeClaude.write(#"""
        import json, sys
        def say(line):
            print(json.dumps(line), flush=True)
        def words(model, text):
            say({"type": "assistant", "message": {"id": "msg-" + text, "model": model, "content": [{"type": "text", "text": text}]}})
        turn = 0
        for line in sys.stdin:
            message = json.loads(line)
            if message.get("type") == "control_request":
                say({"type": "control_response", "response": {"subtype": "success", "request_id": message["request_id"]}})
                words("claude-first", "late")
                say({"type": "result", "subtype": "success", "is_error": False, "result": "late"})
                continue
            turn += 1
            say({"type": "system", "subtype": "init", "session_id": "changing", "model": "claude-first" if turn == 1 else "claude-second"})
            words("claude-first", "turn%d" % turn)
            if turn > 1:
                say({"type": "result", "subtype": "success", "is_error": False, "result": "done"})
        """#)
        var spec = AgentProtocol_V1_AgentSpec()
        spec.harness = "claude"
        spec.workingDirectory = FileManager.default.temporaryDirectory.path
        var agent = AgentProtocol_V1_AgentID()
        agent.uuid = "changing"
        agent.dispatcherURL = "http://dispatcher"
        let core = AgentCore(agent: agent, spec: spec, launch: HarnessLaunch(executable: script, arguments: []))
        func said(_ words: String) async throws {
            for _ in 0..<250 {
                if await core.entries.contains(where: { $0.role != .user && $0.text == words }) { return }
                try await Task.sleep(for: .milliseconds(20))
            }
            XCTFail("never said \(words)")
        }
        try await core.start()
        await core.send(id: "m1", text: "go")
        try await said("turn1")
        await core.changeModel("claude-second", effort: "")
        try await said("late")
        var model = await core.state.model
        XCTAssertEqual(model, "claude-second")
        for _ in 0..<250 where await core.state.busy { try await Task.sleep(for: .milliseconds(20)) }
        await core.send(id: "m2", text: "again")
        try await said("turn2")
        model = await core.state.model
        XCTAssertEqual(model, "claude-first", "the next turn's answer came from the first all the same")
        await core.stop(grace: .milliseconds(200))
    }
}
