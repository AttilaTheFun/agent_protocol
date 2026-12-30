// The context through a compaction, through AgentCore: a request's tokens
// are context_used; Claude Code's compact_boundary sets it to the size
// after (post_tokens), or, saying none, makes it 0 and says what it held
// (context_compacted) until the next request's tokens replace both.

import AgentProtocol
import AgentWrapper
import XCTest

final class CompactionTests: XCTestCase {
    /// A turn of `/compact` after a full context, then the next request.
    static let recorded = [
        #"{"type":"assistant","message":{"id":"msg_1","role":"assistant","content":[{"type":"text","text":"Long."}],"usage":{"input_tokens":4,"cache_creation_input_tokens":96,"cache_read_input_tokens":917400}},"session_id":"replay-session","parent_tool_use_id":null}"#,
        #"{"type":"system","subtype":"compact_boundary","compact_metadata":{"trigger":"manual","pre_tokens":918000,"post_tokens":15784},"session_id":"replay-session"}"#,
        #"{"type":"assistant","message":{"id":"msg_2","role":"assistant","content":[{"type":"text","text":"Short."}],"usage":{"input_tokens":4,"cache_creation_input_tokens":20996,"cache_read_input_tokens":0}},"session_id":"replay-session","parent_tool_use_id":null}"#,
        #"{"type":"result","subtype":"success","is_error":false,"result":"Short.","session_id":"replay-session"}"#,
    ]

    /// The states' context through a replay of `lines`, each change once.
    private func contexts(of lines: [String]) async throws -> [String] {
        try await said(of: lines) { "used \($0.contextUsed), compacted \($0.contextCompacted)" }
    }

    /// Every state's `words` through a replay of `lines`, each change once.
    private func said(of lines: [String], words: @escaping @Sendable (AgentProtocol_V1_EphemeralState) -> String) async throws -> [String] {
        let recording = FileManager.default.temporaryDirectory.appendingPathComponent("compaction-\(UUID().uuidString.prefix(8)).jsonl")
        try Data(lines.joined(separator: "\n").utf8).write(to: recording)
        defer { try? FileManager.default.removeItem(at: recording) }
        var spec = AgentProtocol_V1_AgentSpec()
        spec.harness = "claude"
        spec.workingDirectory = FileManager.default.temporaryDirectory.path
        var agent = AgentProtocol_V1_AgentID()
        agent.uuid = "compaction"
        agent.dispatcherURL = "http://dispatcher"
        let core = AgentCore(agent: agent, spec: spec, launch: HarnessLaunch(executable: FakeClaude.replaying, arguments: [recording.path]))
        let watching = await core.attach()
        try await core.start()
        await core.send(id: "m1", text: "/compact")
        let watch = Task {
            var said: [String] = []
            var began = false
            for await output in watching.changes {
                guard case .state(let state) = output, began || state.busy else { continue }
                began = true
                let words = words(state)
                if words != said.last { said.append(words) }
                if !state.busy { break }
            }
            return said
        }
        let timeout = Task {
            try await Task.sleep(for: .seconds(10))
            watch.cancel()
        }
        let states = await watch.value
        timeout.cancel()
        await core.stop(grace: .milliseconds(200))
        return states
    }

    /// A boundary that says its size after (post_tokens) is the context at once.
    func testACompactionThatSaysItsSizeIsTheContextAtOnce() async throws {
        let states = try await contexts(of: Self.recorded)
        XCTAssertEqual(states, ["used 0, compacted 0", "used 917500, compacted 0", "used 15784, compacted 0", "used 21000, compacted 0"])
    }

    /// One that doesn't says what the context held, until the next request.
    func testACompactionSaysWhatTheContextHeldUntilTheNextRequest() async throws {
        var lines = Self.recorded
        lines[1] = #"{"type":"system","subtype":"compact_boundary","compact_metadata":{"trigger":"auto","pre_tokens":918000},"session_id":"replay-session"}"#
        let states = try await contexts(of: lines)
        XCTAssertEqual(states, ["used 0, compacted 0", "used 917500, compacted 0", "used 0, compacted 918000", "used 21000, compacted 0"])
    }

    static let begins = #"{"type":"system","subtype":"status","status":"compacting","compact_output_chars":0,"session_id":"replay-session"}"#

    private func compacting(through lines: [String]) async throws -> [String] {
        try await said(of: lines) { "\($0.busy ? "busy" : "idle") \($0.compactingSince > 0 ? "compacting" : "-")" }
    }

    /// Said from Claude's line that it begins to the one that it ended,
    /// as Claude Code 2.1.356 writes them.
    func testACompactionIsSaidWhileItGoesOn() async throws {
        let ends = #"{"type":"system","subtype":"status","status":null,"compact_result":"success","session_id":"replay-session"}"#
        let states = try await compacting(through: [Self.recorded[0], Self.begins, ends] + Self.recorded[1...])
        XCTAssertEqual(states, ["busy -", "busy compacting", "busy -", "idle -"])
    }

    /// Interrupted (or failed): Claude says so, and the turn ends.
    func testAnInterruptedCompactionIsOver() async throws {
        let ends = #"{"type":"system","subtype":"status","status":null,"compact_result":"failed","compact_error":"aborted","session_id":"replay-session"}"#
        let states = try await compacting(through: [Self.recorded[0], Self.begins, ends, Self.recorded[3]])
        XCTAssertEqual(states, ["busy -", "busy compacting", "busy -", "idle -"])
    }

    /// The turn's end is its end too, should Claude never say it.
    func testATurnsEndEndsItsCompaction() async throws {
        let states = try await compacting(through: [Self.recorded[0], Self.begins, Self.recorded[3]])
        XCTAssertEqual(states, ["busy -", "busy compacting", "busy -", "idle -"])
    }
}
