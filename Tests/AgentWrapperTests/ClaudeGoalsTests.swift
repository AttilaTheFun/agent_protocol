// Claude's goals met, read from its session's log at each turn's end
// (ClaudeGoals): a met goal_status attachment is a goal-met row, under its
// record's id; one not met, or any other line, isn't; each is read once,
// and a line not yet whole waits for its end.

import AgentProtocol
@testable import AgentWrapper
import Foundation
import XCTest

final class ClaudeGoalsTests: XCTestCase {
    func testAMetGoalIsARowOnce() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("claude-goals-\(UUID().uuidString)", isDirectory: true)
        let work = root.appendingPathComponent("work", isDirectory: true)
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appendingPathComponent("claude", isDirectory: true)
        let project = folder.appendingPathComponent("projects/" + ConversationReturn.projectKey(for: work.path), isDirectory: true)
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        let log = project.appendingPathComponent("s1.jsonl")
        func line(_ object: [String: Any]) throws -> String {
            String(decoding: try JSONSerialization.data(withJSONObject: object), as: UTF8.self) + "\n"
        }
        // The wrapper began at `start`: a record is written before it or after.
        let start = Date(timeIntervalSince1970: 2_000_000_000)
        let stamp = ISO8601DateFormatter()
        stamp.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        func goal(_ uuid: String, met: Bool, reason: String? = nil, at seconds: Double = 5) throws -> String {
            var attachment: [String: Any] = ["type": "goal_status", "condition": "All tests pass", "met": met]
            if let reason { attachment["reason"] = reason }
            return try line(["type": "attachment", "uuid": uuid, "attachment": attachment,
                             "timestamp": stamp.string(from: start.addingTimeInterval(seconds))])
        }
        var goals = ClaudeGoals(folder: folder, since: start)
        XCTAssertEqual(goals.met(sessionID: "s1", workingDirectory: work.path), [], "no log yet")
        // A goal met before it began (a resumed session's, a fork's copy) is passed over.
        try (try goal("g0", met: true, reason: "Before", at: -60) + (try goal("g1", met: false))
             + (try line(["type": "user", "uuid": "u1", "message": ["role": "user", "content": "hi"]]))
             + (try goal("g2", met: true, reason: "The suite passes"))).write(to: log, atomically: true, encoding: .utf8)
        let first = goals.met(sessionID: "s1", workingDirectory: work.path)
        XCTAssertEqual(first.count, 1)
        XCTAssertEqual(first.first?.id, "claude-goal-met-g2")
        XCTAssertEqual(first.first?.role, .tool)
        XCTAssertEqual(first.first?.toolName, "goal-met")
        XCTAssertEqual(first.first?.text, "The suite passes")
        XCTAssertEqual(goals.met(sessionID: "s1", workingDirectory: work.path), [], "once")
        // A line half written waits for its end.
        let handle = try FileHandle(forWritingTo: log)
        handle.seekToEndOfFile()
        let next = try goal("g3", met: true)
        handle.write(Data(next.prefix(20).utf8))
        XCTAssertEqual(goals.met(sessionID: "s1", workingDirectory: work.path), [])
        handle.write(Data(next.dropFirst(20).utf8))
        try handle.close()
        XCTAssertEqual(goals.met(sessionID: "s1", workingDirectory: work.path).map(\.text), ["All tests pass"], "no reason: the condition")
    }
}
