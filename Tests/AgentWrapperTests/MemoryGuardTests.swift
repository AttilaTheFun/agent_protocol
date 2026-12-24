// The memory guard (MemoryGuard, ProcessTree), as Visor's agent host keeps
// it: the harness and what it runs weighed, the total told when it moves,
// and past the limit the process holding the most asked to stop, made to
// five seconds later, and the session told which and why
// (WrapperMessage.notice). A live run: a command the agent ran grows past
// the limit and is stopped, the agent carrying on.

@testable import AgentWrapper
import AgentProtocol
import XCTest

final class MemoryGuardTests: XCTestCase {
    static let mb: UInt64 = 1 << 20

    func tree(_ entries: [(Int32, Int32, String, UInt64)]) -> ProcessTree {
        ProcessTree(root: 10, table: entries.map { ($0.0, $0.1, ProcessTree.Member(pid: $0.0, name: $0.2, memory: $0.3)) })
    }

    func testATreeIsTheRootAndWhatItStarted() {
        let weighed = tree([(10, 1, "claude", 300 * Self.mb), (11, 10, "bash", 5 * Self.mb), (12, 11, "node", 900 * Self.mb),
                            (20, 1, "other", 4000 * Self.mb)])
        XCTAssertEqual(weighed.members.map(\.pid), [10, 11, 12], "another's process isn't the agent's")
        XCTAssertEqual(weighed.memory, 1205 * Self.mb)
        XCTAssertEqual(weighed.largest?.name, "node")
    }

    func testPastTheLimitTheLargestIsStoppedThenKilled() {
        var guarding = MemoryGuard(limit: 1000 * Self.mb)
        let start = Date(timeIntervalSince1970: 1000)
        let within = guarding.weigh(tree([(10, 1, "claude", 300 * Self.mb)]), root: 10, now: start)
        XCTAssertEqual(within.tell, 300 * Self.mb)
        XCTAssertNil(within.step)
        let over = tree([(10, 1, "claude", 300 * Self.mb), (12, 10, "node", 900 * Self.mb)])
        let first = guarding.weigh(over, root: 10, now: start.addingTimeInterval(5))
        guard case .stop(let pid, let notice) = first.step else { return XCTFail("\(String(describing: first.step))") }
        XCTAssertEqual(pid, 12)
        XCTAssertEqual(notice, "Visor stopped node (process 12), which was using 0.9 GB: this session's agent and what it runs were using 1.2 GB, "
                       + "over the session's limit of 1.0 GB.")
        XCTAssertNil(guarding.weigh(over, root: 10, now: start.addingTimeInterval(8)).step, "a moment to stop")
        XCTAssertEqual(guarding.weigh(over, root: 10, now: start.addingTimeInterval(11)).step, .kill(pid: 12), "made to past five seconds")
        // The agent itself, when it holds the most.
        var again = MemoryGuard(limit: 100 * Self.mb)
        guard case .stop(10, let words) = again.weigh(tree([(10, 1, "claude", 300 * Self.mb)]), root: 10).step else { return XCTFail() }
        XCTAssertTrue(words.hasPrefix("Visor stopped the agent itself"), words)
        // No limit: weighed and told, never stopped.
        var none = MemoryGuard(limit: 0)
        XCTAssertNil(none.weigh(over, root: 10).step)
    }

    /// A stand-in whose turn runs a command (a second python) that holds
    /// 200 MB and waits; it says when the command ended, and goes on.
    static let script = #"""
    import json, subprocess, sys
    def say(line):
        print(json.dumps(line), flush=True)
    for line in sys.stdin:
        message = json.loads(line)
        if message.get("type") != "user":
            continue
        say({"type": "system", "subtype": "init", "session_id": "memory-session", "model": "m"})
        status = subprocess.call([sys.executable, "-c", "import time; held = bytearray(200 * 1024 * 1024); held[::4096] = b'x' * len(held[::4096]); time.sleep(30)"])
        say({"type": "assistant", "message": {"id": "msg-1", "content": [{"type": "text", "text": "the command ended: %d" % status}]}})
        say({"type": "result", "subtype": "success", "is_error": False, "result": "done"})
    """#

    func testACommandPastTheLimitIsStoppedAndTheAgentGoesOn() async throws {
        var spec = AgentProtocol_V1_AgentSpec()
        spec.harness = "claude"
        spec.workingDirectory = FileManager.default.temporaryDirectory.path
        spec.memoryLimit = 120 * Self.mb
        var agent = AgentProtocol_V1_AgentID()
        agent.uuid = "memory"
        agent.dispatcherURL = "http://dispatcher"
        let core = AgentCore(agent: agent, spec: spec, launch: HarnessLaunch(executable: FakeClaude.write(Self.script), arguments: []),
                             memoryInterval: .milliseconds(200))
        let changes = await core.attach().changes
        try await core.start()
        await core.send(id: "m1", text: "build it")
        let watch = Task {
            var notices: [String] = []
            var heaviest: UInt64 = 0
            for await output in changes {
                switch output {
                case .notice(let words): notices.append(words)
                case .state(let state):
                    heaviest = max(heaviest, state.memory)
                    if !notices.isEmpty, !state.busy { return (notices, heaviest) }
                default: continue
                }
            }
            return (notices, heaviest)
        }
        let timeout = Task {
            try await Task.sleep(for: .seconds(30))
            watch.cancel()
        }
        let (notices, heaviest) = await watch.value
        timeout.cancel()
        XCTAssertEqual(notices.count, 1, "\(notices)")
        // The command, not the agent. Compared case-insensitively because the
        // name is the platform's: macOS reports the interpreter as `Python`
        // (its pbi_name), Linux as `python3` (comm in /proc); both are right.
        XCTAssertTrue(notices.first?.lowercased().hasPrefix("visor stopped python") == true,
                      "the command, not the agent: \(notices)")
        XCTAssertGreaterThan(heaviest, 120 * Self.mb, "the total told as it grew")
        let rows = await core.entries.map(\.text)
        // Asked to stop (SIGTERM), or made to five seconds later (SIGKILL)
        // where it ignores that (as a command started under a runner that
        // ignores SIGTERM does): either way, stopped, and the agent goes on.
        let stopped = ["-15", "143", "-9", "137"].map { "the command ended: " + $0 }
        XCTAssertTrue(rows.contains { stopped.contains($0) }, "stopped; the agent went on: \(rows)")
        await core.stop(grace: .milliseconds(200))
    }
}
