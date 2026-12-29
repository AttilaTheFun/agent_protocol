// What the kernel ended for memory in a session's group, read from its log
// (/dev/kmsg): the group's own count says that it did, the log which process
// and how much that held.

import Foundation
#if canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

final class KernelKills {
    struct Kill: Equatable, Sendable {
        var name: String
        /// What it held, its files in memory too.
        var memory: UInt64
        /// Whether the session's own limit was reached, not the container's.
        var ownLimit: Bool
    }

    private let log: Int32
    private let group: String
    /// The kill the log has begun to tell: its first line names the groups.
    private var began: (task: String, ownLimit: Bool)?

    /// Of the group whose folder is `group`, from now on.
    init(group: String, log path: String = "/dev/kmsg") {
        self.group = group
        log = open(path, O_RDONLY | O_NONBLOCK | O_CLOEXEC)
        if log >= 0 { lseek(log, 0, SEEK_END) }
    }

    deinit { if log >= 0 { _ = close(log) } }

    /// Those since the last look.
    func new() -> [Kill] {
        guard log >= 0 else { return [] }
        var kills: [Kill] = [], buffer = [UInt8](repeating: 0, count: 8192)
        while true {
            // One record a read; those overwritten before they were read are skipped.
            let count = read(log, &buffer, buffer.count)
            if count < 0, errno == EPIPE || errno == EINTR { continue }
            guard count > 0 else { return kills }
            let record = String(decoding: buffer[..<count], as: UTF8.self)
            if let start = record.firstIndex(of: ";"), let kill = take(String(record[record.index(after: start)...].prefix { $0 != "\n" })) {
                kills.append(kill)
            }
        }
    }

    /// One line of the log's words.
    func take(_ line: String) -> Kill? {
        if line.hasPrefix("oom-kill:") {
            began = nil
            guard let task = Self.between("task_memcg=", ",task=", in: line), let limited = line.range(of: "constraint="),
                  task.split(separator: "/").last.map(String.init) == group else { return nil }
            let own = line[limited.upperBound...].hasPrefix("CONSTRAINT_MEMCG") && Self.between("oom_memcg=", ",task_memcg=", in: line) == task
            began = (task, own)
            return nil
        }
        guard let began, let start = line.range(of: "Killed process "), let open = line[start.upperBound...].firstIndex(of: "("),
              let end = line.range(of: ") total-vm:", options: .backwards), open < end.lowerBound else { return nil }
        self.began = nil
        let held = ["anon-rss:", "shmem-rss:"].reduce(UInt64(0)) { $0 + (Self.between($1, "kB", in: line).flatMap { UInt64($0) } ?? 0) }
        return Kill(name: String(line[line.index(after: open)..<end.lowerBound]), memory: held << 10, ownLimit: began.ownLimit)
    }

    private static func between(_ start: String, _ end: String, in line: String) -> String? {
        guard let from = line.range(of: start), let to = line.range(of: end, range: from.upperBound..<line.endIndex) else { return nil }
        return String(line[from.upperBound..<to.lowerBound])
    }
}
