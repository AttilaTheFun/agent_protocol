// The memory guard, as Visor's agent host keeps it (visor-agent-host's
// AgentHost+Memory and ProcessTree): every few seconds the harness and
// everything it started are weighed. Past the limit, the process holding
// the most is asked to stop, and made to a few seconds later: usually a
// command the agent ran, which the agent sees fail and can do otherwise;
// the harness itself when it is what holds the memory. The session is told
// which, and why.

import CAgentPOSIX
import Foundation

/// A process and everything it started, as they stand now.
struct ProcessTree: Sendable {
    struct Member: Equatable, Sendable {
        var pid: Int32
        var name: String
        var memory: UInt64
    }

    /// The root first, then what it started, and what those started.
    let members: [Member]

    /// The tree under `root` now; empty when it is not running.
    init(root: Int32) {
        var table = [agent_process](repeating: agent_process(), count: 8192)
        let count = Int(agent_processes(&table, Int32(table.count)))
        self.init(root: root, table: table.prefix(max(0, count)).map { process in
            let name = withUnsafeBytes(of: process.name) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
            return (process.pid, process.parent, Member(pid: process.pid, name: name, memory: process.memory))
        })
    }

    /// The tree under `root` among these processes (each with its parent).
    init(root: Int32, table: [(pid: Int32, parent: Int32, member: Member)]) {
        var children: [Int32: [Member]] = [:]
        var rootMember: Member?
        for entry in table {
            if entry.pid == root { rootMember = entry.member }
            children[entry.parent, default: []].append(entry.member)
        }
        guard let rootMember else { members = []; return }
        var found = [rootMember]
        var index = 0
        var seen: Set<Int32> = [root]
        while index < found.count {
            for child in children[found[index].pid] ?? [] where seen.insert(child.pid).inserted { found.append(child) }
            index += 1
        }
        members = found
    }

    var memory: UInt64 { members.reduce(0) { $0 + $1.memory } }

    /// The one holding the most.
    var largest: Member? { members.max { $0.memory < $1.memory } }
}

/// What the guard decided about one weighing.
struct MemoryGuard: Sendable {
    /// The limit, in bytes (0: none).
    var limit: UInt64
    /// The total last told.
    private(set) var told: UInt64 = 0
    /// The processes asked to stop, and when.
    private var stopping: [Int32: Date] = [:]

    init(limit: UInt64) { self.limit = limit }

    enum Step: Equatable {
        /// Ask it to stop (SIGTERM), and say so.
        case stop(pid: Int32, notice: String)
        /// It didn't: make it (SIGKILL).
        case kill(pid: Int32)
    }

    /// The tree weighed: the total to tell when it has moved by more than a
    /// little (2%, at least 16 MB), and what to do about the limit.
    mutating func weigh(_ tree: ProcessTree, root: Int32, now: Date = Date()) -> (tell: UInt64?, step: Step?) {
        let total = tree.memory
        var tell: UInt64?
        if total.distance(to: told).magnitude > max(told / 50, 16 << 20) {
            told = total
            tell = total
        }
        let running = Set(tree.members.map(\.pid))
        stopping = stopping.filter { running.contains($0.key) }
        guard limit > 0, total > limit, let largest = tree.largest else { return (tell, nil) }
        if let asked = stopping[largest.pid] {
            return (tell, now.timeIntervalSince(asked) > 5 ? .kill(pid: largest.pid) : nil)
        }
        stopping[largest.pid] = now
        let which = largest.pid == root ? "the agent itself" : "\(largest.name) (process \(largest.pid))"
        return (tell, .stop(pid: largest.pid, notice: "Visor stopped \(which), which was using \(Self.gigabytes(largest.memory)): "
                + "this session's agent and what it runs were using \(Self.gigabytes(total)), over the session's limit of \(Self.gigabytes(limit))."))
    }

    /// "12.3 GB".
    static func gigabytes(_ bytes: UInt64) -> String {
        let tenths = (bytes * 10 + (1 << 29)) >> 30
        return "\(tenths / 10).\(tenths % 10) GB"
    }
}
