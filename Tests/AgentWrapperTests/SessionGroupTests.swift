// A session's own control group (SessionGroup), what the kernel ended in it
// (KernelKills) and what the session is told. The groups themselves need a
// container of the test's own: tried by hand, with the capabilities agents have.

@testable import AgentWrapper
import AgentProtocol
import XCTest

final class SessionGroupTests: XCTestCase {
    static let mb: UInt64 = 1 << 20
    static let ours = "session-0b54c0de-0000-4000-8000-000000000001"

    func testAKillIsReadFromTheKernelsLog() {
        let kills = KernelKills(group: Self.ours, log: "/nowhere")
        func began(_ constraint: String, by: String, in group: String) -> String {
            "oom-kill:constraint=\(constraint),nodemask=(null),cpuset=x,mems_allowed=0,oom_memcg=\(by),task_memcg=\(group),task=cc1plus,pid=812,uid=0"
        }
        let killed = "Memory cgroup out of memory: Killed process 812 (cc1 (plus), x) total-vm:9000000kB, anon-rss:2097152kB, file-rss:4kB, shmem-rss:1048576kB, UID:0 pgtables:4kB oom_score_adj:500"
        let own = "/container/x/" + Self.ours
        XCTAssertNil(kills.take(began("CONSTRAINT_MEMCG", by: own, in: own)))
        XCTAssertEqual(kills.take(killed), .init(name: "cc1 (plus), x", memory: 3 << 30, ownLimit: true))
        XCTAssertNil(kills.take(killed), "told once")
        XCTAssertNil(kills.take(began("CONSTRAINT_MEMCG", by: "/container/x", in: own)))
        XCTAssertEqual(kills.take(killed)?.ownLimit, false, "the container's limit")
        XCTAssertNil(kills.take(began("CONSTRAINT_MEMCG", by: own + "2", in: own + "2")))
        XCTAssertNil(kills.take(killed), "another session's")
        XCTAssertEqual(kills.new(), [])
    }

    func testTheHarnessIsEndedLastAndFilesInMemoryCount() {
        func member(_ pid: Int32, _ name: String, _ mb: UInt64) -> ProcessTree.Member { .init(pid: pid, name: name, memory: mb * Self.mb) }
        let limit: UInt64 = 1000 * Self.mb
        func step(_ members: [ProcessTree.Member], _ total: UInt64, files: UInt64 = 0) -> MemoryGuard.Step? {
            var guarding = MemoryGuard(limit: limit)
            return guarding.weigh(ProcessTree(members: members, counted: (total * Self.mb, files * Self.mb), kept: [1, 10]), root: 10).step
        }
        let wrapper = member(1, "agent-wrapper", 30), claude = member(10, "claude", 500)
        XCTAssertNil(step([wrapper, claude, member(12, "java", 400)], 940))
        XCTAssertEqual(step([wrapper, claude, member(12, "java", 400)], 960), .stop(pid: 12, notice: "Visor stopped java (process 12), which was using 0.4 GB: "
            + "this session's agent and what it runs were using 0.9 GB of the 1.0 GB the session may use."), "not the harness, though that holds more")
        guard case .stop(12, let words) = step([wrapper, claude, member(12, "java", 100)], 960, files: 300) else { return XCTFail() }
        XCTAssertTrue(words.hasSuffix(" Files in memory (in /dev/shm) and memory shared between processes hold 0.3 GB; such files stay until they're deleted."), words)
        guard case .stop(10, _) = step([wrapper, member(10, "claude", 900), member(12, "sh", 2)], 960) else { return XCTFail("the harness, when it is what holds the memory") }
    }

    /// The real harness is kept where another process starts it and stays:
    /// not what the harness runs, nor one of its name that a command started.
    func testTheWholeOfTheHarnessIsKept() {
        func entry(_ pid: Int32, _ parent: Int32, _ name: String) -> (pid: Int32, parent: Int32, member: ProcessTree.Member) {
            (pid, parent, .init(pid: pid, name: name, memory: Self.mb))
        }
        let table = [entry(12, 11, "codex"), entry(10, 1, "node"), entry(11, 10, "codex"), entry(13, 11, "bash"), entry(14, 13, "codex"),
                     entry(15, 10, "java"), entry(20, 1, "codex")]
        XCTAssertEqual(ProcessTree.harness(10, program: "codex", table: table), [10, 11, 12])
        XCTAssertEqual(ProcessTree.harness(10, program: "claude", table: table), [10], "as it is")
        XCTAssertEqual(["", "claude", "ori-claude", "codex", "ori-codex", "antigravity"].map(HarnessLaunch.program(of:)),
                       ["claude", "claude", "claude", "codex", "codex", "agy"])
        // The harness's own process, not the one that started it, is what holds the memory.
        var guarding = MemoryGuard(limit: 1000 * Self.mb)
        let members: [ProcessTree.Member] = [.init(pid: 10, name: "node", memory: 40 * Self.mb), .init(pid: 11, name: "codex", memory: 900 * Self.mb)]
        guard case .stop(11, let words)? = guarding.weigh(ProcessTree(members: members, counted: (980 * Self.mb, 0), kept: [10, 11]), root: 10).step else { return XCTFail() }
        XCTAssertTrue(words.hasPrefix("Visor stopped the agent itself, "), words)
    }

    func testWhatIsSaidOfAKill() {
        let guarding = MemoryGuard(limit: 24 << 30)
        XCTAssertEqual(guarding.notice(of: .init(name: "java", memory: 20 << 30, ownLimit: true), files: 0),
                       "The system ended java, which was using 20.0 GB: this session's agent and what it runs had reached the 24.0 GB the session may use.")
        XCTAssertEqual(guarding.notice(of: .init(name: "java", memory: 20 << 30, ownLimit: false), files: 0),
                       "The system ended java, which was using 20.0 GB: the container this session shares had run out of memory.")
        XCTAssertTrue(guarding.notice(of: nil, files: 0).hasPrefix("The system ended a process of this session's: "))
        XCTAssertTrue(MemoryGuard(limit: 0).notice(of: nil, files: 5 << 30).hasSuffix("ran out of memory."))
    }

    /// Nothing is made or moved where groups aren't a container's own.
    func testWithoutGroupsTheSessionIsAsItWas() throws {
        let id = "0b54c0de-0000-4000-8000-000000000001"
        XCTAssertThrowsError(try SessionGroup.join(id, limit: 0, root: "/nowhere"))
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        // The machine's own root: controllers, but no type.
        try "cpu memory\n".write(to: folder.appendingPathComponent("cgroup.controllers"), atomically: false, encoding: .utf8)
        XCTAssertThrowsError(try SessionGroup.join(id, limit: 0, root: folder.path))
        for name in ["../x", "", "a b", "a.b", String(repeating: "a", count: 65)] {
            XCTAssertThrowsError(try SessionGroup.join(name, limit: 0, root: folder.path)) { XCTAssertTrue("\($0)".contains("can't name one"), "\($0)") }
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), ["cgroup.controllers"])
        XCTAssertEqual(try WrapperOptions(arguments: [], environment: ["AGENT_ID": "\(id)@http://d", "AGENT_OWN_GROUP": "a1"]).ownGroup, "a1")
        XCTAssertNil(try WrapperOptions(arguments: [], environment: ["AGENT_ID": "\(id)@http://d"]).ownGroup)
    }
}
