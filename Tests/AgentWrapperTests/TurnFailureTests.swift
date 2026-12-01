// A turn that ends in error is told to the driver (WrapperMessage.failure),
// before the state that ends it: Claude Code signed out says "Not logged in
// · Please run /login" (Claude Code 2.1.333, recorded with no credentials).
// An interrupted turn's error result is the stop asked for, not a failure.

import AgentProtocol
import AgentWrapper
import XCTest

final class TurnFailureTests: XCTestCase {
    /// Claude Code with no sign-in, as it answered a turn (recorded; its
    /// init and result trimmed to what the wrapper reads): its words as an
    /// assistant row marked `authentication_failed`, and an `is_error`
    /// result saying the same.
    static let signedOutScript = #"""
    import json, sys
    def say(line):
        print(json.dumps(line), flush=True)
    for line in sys.stdin:
        message = json.loads(line)
        if message.get("type") != "user":
            continue
        say({"type": "system", "subtype": "init", "session_id": "6a6778c5-5958-40b2-98b7-1ed767806b05",
             "model": "claude-opus-5-5", "permissionMode": "bypassPermissions", "apiKeySource": "none"})
        say({"type": "system", "subtype": "status", "status": "requesting", "session_id": "6a6778c5-5958-40b2-98b7-1ed767806b05"})
        say({"type": "assistant", "message": {"id": "71fb2a46-99fb-4f15-867e-d73e8bbdb0d9", "model": "<synthetic>", "role": "assistant",
             "stop_reason": "stop_sequence", "type": "message",
             "content": [{"type": "text", "text": "Not logged in · Please run /login"}]},
             "parent_tool_use_id": None, "session_id": "6a6778c5-5958-40b2-98b7-1ed767806b05",
             "uuid": "7790fcc4-0163-4752-a542-c7a0f5d50c9b", "error": "authentication_failed", "is_api_error_message": True})
        say({"type": "result", "subtype": "success", "is_error": True, "num_turns": 1, "terminal_reason": "api_error",
             "result": "Not logged in · Please run /login", "session_id": "6a6778c5-5958-40b2-98b7-1ed767806b05",
             "uuid": "157a8fb2-fd3a-48d0-ad07-9e0237ce6e5f"})
    """#

    static let signedOut = FakeClaude.write(signedOutScript)

    static func core(_ executable: String, _ arguments: [String] = [], id: String) -> AgentCore {
        var spec = AgentProtocol_V1_AgentSpec()
        spec.harness = "claude"
        spec.workingDirectory = FileManager.default.temporaryDirectory.path
        var agent = AgentProtocol_V1_AgentID()
        agent.uuid = id
        agent.dispatcherURL = "http://dispatcher"
        return AgentCore(agent: agent, spec: spec, launch: HarnessLaunch(executable: executable, arguments: arguments))
    }

    /// What is told until the turn's end: failures as "failure: …", states
    /// as "busy" or "idle" (each change once), within ten seconds.
    static func told(_ changes: AsyncStream<WrapperOutput>, ends: Int = 1) async -> [String] {
        let watch = Task {
            var said: [String] = []
            var began = false
            var idles = 0
            for await output in changes {
                switch output {
                case .failure(let words): said.append("failure: " + words)
                case .state(let state):
                    guard began || state.busy else { continue }
                    began = true
                    let word = state.busy ? "busy" : "idle"
                    if word != said.last { said.append(word) }
                    if !state.busy {
                        idles += 1
                        if idles == ends { return said }
                    }
                default: continue
                }
            }
            return said
        }
        let timeout = Task {
            try await Task.sleep(for: .seconds(10))
            watch.cancel()
        }
        let said = await watch.value
        timeout.cancel()
        return said
    }

    func testASignedOutTurnsFailureIsToldBeforeItsEnd() async throws {
        let core = Self.core(Self.signedOut, id: "signed-out")
        let changes = await core.attach().changes
        try await core.start()
        await core.send(id: "m1", text: "Say hi.")
        let said = await Self.told(changes)
        XCTAssertEqual(said, ["busy", "failure: Not logged in · Please run /login", "idle"])
        let rows = await core.entries.map { "\($0.role == .user ? "user" : "agent"): \($0.text)" }
        XCTAssertEqual(rows, ["user: Say hi.", "agent: Not logged in · Please run /login"], "its words a row too, as on the host path")
        // Free for the next message, which fails the same way.
        let waits = await core.send(id: "m2", text: "again")
        XCTAssertFalse(waits)
        await core.stop(grace: .milliseconds(200))
    }

    /// An interrupt ends the turn with Claude's error_during_execution
    /// result: the stop asked for, told as the turn's end alone.
    func testAnInterruptedTurnIsNoFailure() async throws {
        let core = Self.core(FakeClaude.interruptible, id: "interrupted")
        let changes = await core.attach().changes
        try await core.start()
        await core.send(id: "m1", text: "slow work")
        for _ in 0..<200 where !(await core.entries.contains { $0.text == "working on: slow work" }) {
            try await Task.sleep(for: .milliseconds(20))
        }
        let sent = await core.interrupt()
        XCTAssertTrue(sent)
        let said = await Self.told(changes)
        XCTAssertEqual(said, ["busy", "idle"], "no failure for an interrupt")
        await core.stop(grace: .milliseconds(200))
    }
}
