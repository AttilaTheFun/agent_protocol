// What an agent runs in the background, told in its state
// (EphemeralState.background) as Claude Code says it
// (`background_tasks_changed`, whole each time): a subagent sent off, then
// nothing once it has ended.

import AgentProtocol
import AgentWrapper
import XCTest

final class BackgroundTests: XCTestCase {
    /// A stand-in whose turn sends a subagent off in the background, ends,
    /// and a moment later says the subagent has ended.
    static let script = #"""
    import json, sys, time
    def say(line):
        print(json.dumps(line), flush=True)
    for line in sys.stdin:
        message = json.loads(line)
        if message.get("type") != "user":
            continue
        say({"type": "system", "subtype": "init", "session_id": "bg-session", "model": "claude-opus-5-5"})
        say({"type": "system", "subtype": "background_tasks_changed", "tasks": [
            {"task_id": "a1b2", "task_type": "local_agent", "description": "Count the files"}]})
        say({"type": "assistant", "message": {"id": "msg-1", "content": [{"type": "text", "text": "Sent it off."}]}})
        say({"type": "result", "subtype": "success", "is_error": False, "result": "Sent it off."})
        time.sleep(0.3)
        say({"type": "system", "subtype": "background_tasks_changed", "tasks": []})
    """#

    static let path = FakeClaude.write(script)

    func testWhatRunsInTheBackgroundIsToldWholeEachTime() async throws {
        var spec = AgentProtocol_V1_AgentSpec()
        spec.harness = "claude"
        spec.workingDirectory = FileManager.default.temporaryDirectory.path
        var agent = AgentProtocol_V1_AgentID()
        agent.uuid = "background"
        agent.dispatcherURL = "http://dispatcher"
        let core = AgentCore(agent: agent, spec: spec, launch: HarnessLaunch(executable: Self.path, arguments: []))
        let changes = await core.attach().changes
        try await core.start()
        let watch = Task {
            var lists: [[String]] = []
            for await output in changes {
                guard case .state(let state) = output else { continue }
                let list = state.background.map { "\($0.id) \($0.type): \($0.description_p)" }
                if list != lists.last { lists.append(list) }
                if lists.count >= 2, list.isEmpty { break }
            }
            return lists
        }
        let timeout = Task {
            try await Task.sleep(for: .seconds(10))
            watch.cancel()
        }
        await core.send(id: "m1", text: "go")
        let lists = await watch.value
        timeout.cancel()
        XCTAssertEqual(lists, [[], ["a1b2 local_agent: Count the files"], []], "sent off, then ended")
        await core.stop(grace: .milliseconds(200))
    }
}
