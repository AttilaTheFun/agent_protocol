// A session's own control group (Linux, cgroup v2), for a runner whose
// sessions share one container (AGENT_OWN_GROUP): the wrapper puts itself
// in it before the harness starts, so the harness and all it runs, daemons
// that leave its process tree too, share the CPUs evenly with the other
// sessions' (a session alone still has them all), and are held to the
// session's memory limit together. What counts is what the kernel counts:
// files in memory (/dev/shm) as well as the processes' own.
//
// A group with controllers on can't hold processes itself, so the first
// session moves the container's own (its first process, its way out) into
// `main`, which is squeezed last. Processes a runtime adds later follow the
// container's first one there.
//
// It guards against accidents: a process of the same user can leave it.

import Foundation
#if canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

public struct SessionGroup: Sendable {
    public enum Problem: Error, Equatable, CustomStringConvertible {
        /// No groups of its own can be made here (another system, an older kernel).
        case unavailable(String)

        public var description: String {
            switch self {
            case .unavailable(let why): "this session has no group of its own, so its share of the CPUs and memory isn't held apart: \(why)"
            }
        }
    }

    static let prefix = "session-"
    /// Where the container's own processes go.
    static let main = "main"
    /// The memory `main` keeps when the container runs short.
    static let mainKeeps: UInt64 = 1 << 30

    /// Its folder's name: the same when the session's agent starts again, so
    /// that what its last one left running counts still.
    let name: String
    let folder: String

    /// This process, and all it starts from now on, in the group of session
    /// `id`, held to `limit` bytes (0: no limit).
    public static func join(_ id: String, limit: UInt64, root: String = "/sys/fs/cgroup") throws(Problem) -> SessionGroup {
        guard (1...64).contains(id.utf8.count), id.utf8.allSatisfy({ $0 == 45 || (48...57).contains($0) || (97...122).contains($0 | 32) }) else {
            throw .unavailable("“\(id.prefix(64))” can't name one: letters, digits and hyphens can")
        }
        // The machine's own root group has no type: that one isn't ours to divide.
        guard let controllers = read(root, "cgroup.controllers"), read(root, "cgroup.type") != nil else {
            throw .unavailable("no control groups of a container's at \(root)")
        }
        guard words(controllers).contains("memory") else { throw .unavailable("the memory controller isn't there") }
        let turn = open(root, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard turn >= 0 else { throw .unavailable("\(root): \(why())") }
        defer { _ = close(turn) }
        while flock(turn, LOCK_EX) != 0 {
            guard errno == EINTR else { throw .unavailable("\(root): \(why())") }
        }
        try divide(root)
        let group = SessionGroup(name: prefix + id, folder: root + "/" + prefix + id)
        try sweep(root, but: group.name)
        try make(group.folder)
        try group.hold(to: limit)
        try write("\(getpid())", group.folder, "cgroup.procs")
        return group
    }

    /// Held to `limit` bytes from now (0: no limit). The harness and what it
    /// runs have no swap past it.
    func hold(to limit: UInt64) throws(Problem) {
        try Self.write(limit == 0 ? "max" : "\(limit)", folder, "memory.max")
    }

    /// Its processes now.
    var processes: Set<Int32> { Set(Self.words(Self.read(folder, "cgroup.procs") ?? "").compactMap { Int32($0) }) }

    /// What it holds that the kernel can't take back: `total`, and of it the
    /// `files` in memory and memory shared between processes.
    var memory: (total: UInt64, files: UInt64)? {
        guard let stat = Self.read(folder, "memory.stat") else { return nil }
        let figures = Self.figures(stat)
        let files = figures["shmem"] ?? 0
        return ((figures["anon"] ?? 0) + files + (figures["kernel_stack"] ?? 0) + (figures["pagetables"] ?? 0) + (figures["slab_unreclaimable"] ?? 0), files)
    }

    /// How many of its processes the kernel has ended for memory.
    var kills: UInt64 { Self.figures(Self.read(folder, "memory.events") ?? "")["oom_kill"] ?? 0 }

    /// Everything in it but `kept` (the wrapper and its harness) is ended
    /// before those, whatever each holds. What such a process starts begins so.
    func offerFirst(but kept: Set<Int32>, proc: String = "/proc") {
        for pid in processes where !kept.contains(pid) {
            guard Self.read("\(proc)/\(pid)", "oom_score_adj").map({ (Int($0.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0) < Self.first }) == true else { continue }
            try? Self.write("\(Self.first)", "\(proc)/\(pid)", "oom_score_adj")
        }
    }

    /// Of 1000: half the machine's memory more than it holds.
    static let first = 500

    // MARK: The groups

    /// `root` able to hold groups: its processes in `main`, its controllers on.
    private static func divide(_ root: String) throws(Problem) {
        if words(read(root, "cgroup.subtree_control") ?? "").contains("memory") { return }
        try make(root + "/" + main)
        var last = Problem.unavailable("the container's processes couldn't be moved")
        for _ in 0..<50 {
            for pid in words(read(root, "cgroup.procs") ?? "") { try? write(pid, root + "/" + main, "cgroup.procs") }
            do throws(Problem) {
                try write("+memory", root, "cgroup.subtree_control")
            } catch {
                // One started meanwhile: moved the next time round.
                last = error
                usleep(20_000)
                continue
            }
            try? write("+cpu", root, "cgroup.subtree_control")
            try? write("1000", root + "/" + main, "cpu.weight")
            try? write("\(mainKeeps)", root + "/" + main, "memory.low")
            return
        }
        throw last
    }

    /// The groups of sessions that have ended, gone: one with a process left is kept.
    private static func sweep(_ root: String, but name: String) throws(Problem) {
        for old in (try? FileManager.default.contentsOfDirectory(atPath: root)) ?? [] where old.hasPrefix(prefix) && old != name {
            _ = rmdir(root + "/" + old)
        }
    }

    private static func make(_ folder: String) throws(Problem) {
        guard mkdir(folder, 0o755) == 0 || errno == EEXIST else { throw .unavailable("\(folder): \(why())") }
    }

    // MARK: Their files

    static func read(_ folder: String, _ file: String) -> String? { try? String(contentsOfFile: folder + "/" + file, encoding: .utf8) }

    /// One write, as these files take it.
    private static func write(_ words: String, _ folder: String, _ file: String) throws(Problem) {
        let path = folder + "/" + file
        let descriptor = open(path, O_WRONLY | O_CLOEXEC)
        guard descriptor >= 0 else { throw .unavailable("\(path): \(why())") }
        defer { _ = close(descriptor) }
        let bytes = Array(words.utf8)
        #if canImport(Darwin)
        let written = Darwin.write(descriptor, bytes, bytes.count)
        #elseif canImport(Glibc)
        let written = Glibc.write(descriptor, bytes, bytes.count)
        #else
        let written = Musl.write(descriptor, bytes, bytes.count)
        #endif
        guard written == bytes.count else { throw .unavailable("\(path): \(why())") }
    }

    private static func why() -> String { String(cString: strerror(errno)) }

    private static func words(_ text: String) -> [String] { text.split(whereSeparator: \.isWhitespace).map(String.init) }

    /// `name number` lines.
    static func figures(_ text: String) -> [String: UInt64] {
        var figures: [String: UInt64] = [:]
        for line in text.split(separator: "\n") {
            let parts = line.split(separator: " ")
            if parts.count == 2, let number = UInt64(parts[1]) { figures[String(parts[0])] = number }
        }
        return figures
    }
}
