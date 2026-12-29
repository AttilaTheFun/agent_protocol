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

    /// The root first, then what it started, and what those started; or the
    /// whole of a session's group (SessionGroup).
    let members: [Member]
    /// What a group holds as the kernel counts it, and of that its files in
    /// memory; nil for a tree, whose members are added up.
    var counted: (total: UInt64, files: UInt64)?
    /// Those a group offers last: the wrapper and its harness.
    var kept: Set<Int32> = []

    /// The processes of `group` now, `kept` the last to be ended.
    init(group: SessionGroup, kept: Set<Int32>) {
        let inIt = group.processes
        members = Self.table().compactMap { inIt.contains($0.pid) ? $0.member : nil }
        counted = group.memory
        self.kept = kept
    }

    /// A group's, of these.
    init(members: [Member], counted: (total: UInt64, files: UInt64), kept: Set<Int32>) {
        self.members = members
        self.counted = counted
        self.kept = kept
    }

    /// The tree under `root` now; empty when it is not running.
    init(root: Int32) {
        self.init(root: root, table: Self.table())
    }

    /// The harness: the process started, `root`, and where that only starts
    /// the real one and stays (a script, a session's own process), those it
    /// started that run the harness's `program`, one from the other.
    static func harness(_ root: Int32, program: String) -> Set<Int32> { harness(root, program: program, table: table()) }

    static func harness(_ root: Int32, program: String, table: [(pid: Int32, parent: Int32, member: Member)]) -> Set<Int32> {
        var harness: Set<Int32> = [root]
        while true {
            let more = table.filter { $0.member.name == program && harness.contains($0.parent) && !harness.contains($0.pid) }
            if more.isEmpty { return harness }
            harness.formUnion(more.map(\.pid))
        }
    }

    /// Every process there is.
    private static func table() -> [(pid: Int32, parent: Int32, member: Member)] {
        var table = [agent_process](repeating: agent_process(), count: 8192)
        let count = Int(agent_processes(&table, Int32(table.count)))
        return table.prefix(max(0, count)).map { process in
            let name = withUnsafeBytes(of: process.name) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
            return (process.pid, process.parent, Member(pid: process.pid, name: name, memory: process.memory))
        }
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

    var memory: UInt64 { counted?.total ?? members.reduce(0) { $0 + $1.memory } }

    /// The one holding the most; of a group, one not kept if it holds a tenth or more.
    var largest: Member? {
        let most = members.max { $0.memory < $1.memory }
        guard let first = members.filter({ !kept.contains($0.pid) }).max(by: { $0.memory < $1.memory }), first.memory >= memory / 10 else { return most }
        return kept.isEmpty ? most : first
    }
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
        // A group is stopped a little before the kernel would end one of it.
        guard limit > 0, total > (tree.counted == nil ? limit : limit / 20 * 19), let largest = tree.largest else { return (tell, nil) }
        if let asked = stopping[largest.pid] {
            return (tell, now.timeIntervalSince(asked) > 5 ? .kill(pid: largest.pid) : nil)
        }
        stopping[largest.pid] = now
        let which = largest.pid == root || tree.kept.contains(largest.pid) ? "the agent itself" : "\(largest.name) (process \(largest.pid))"
        if let counted = tree.counted {
            return (tell, .stop(pid: largest.pid, notice: "Visor stopped \(which), which was using \(Self.gigabytes(largest.memory)): "
                    + "this session's agent and what it runs were using \(Self.gigabytes(total)) of the \(Self.gigabytes(limit)) the session may use."
                    + Self.words(files: counted.files, of: limit)))
        }
        return (tell, .stop(pid: largest.pid, notice: "Visor stopped \(which), which was using \(Self.gigabytes(largest.memory)): "
                + "this session's agent and what it runs were using \(Self.gigabytes(total)), over the session's limit of \(Self.gigabytes(limit))."))
    }

    /// What to say of a process the kernel ended before the guard could
    /// (nil: it isn't known which), `files` what the group holds in memory still.
    func notice(of kill: KernelKills.Kill?, files: UInt64) -> String {
        let which = kill.map { "\($0.name), which was using \(Self.gigabytes($0.memory))" } ?? "a process of this session's"
        if kill?.ownLimit == false { return "The system ended \(which): the container this session shares had run out of memory." }
        let limit = limit == 0 ? "ran out of memory" : "had reached the \(Self.gigabytes(limit)) the session may use"
        return "The system ended \(which): this session's agent and what it runs \(limit)." + Self.words(files: files, of: self.limit)
    }

    /// Where ending processes may not help: what files in memory hold, when
    /// that's a tenth of the limit.
    private static func words(files: UInt64, of limit: UInt64) -> String {
        guard limit > 0, files >= limit / 10 else { return "" }
        return " Files in memory (in /dev/shm) and memory shared between processes hold \(gigabytes(files)); such files stay until they're deleted."
    }

    /// "12.3 GB".
    static func gigabytes(_ bytes: UInt64) -> String {
        let tenths = (bytes * 10 + (1 << 29)) >> 30
        return "\(tenths / 10).\(tenths % 10) GB"
    }
}
