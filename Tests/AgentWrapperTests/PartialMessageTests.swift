// A turn as Claude Code tells it with --include-partial-messages, through
// AgentCore: thinking as it begins, responding once words begin, a tool's
// call as it begins (its label once its message is whole, the tool started
// once), its result, more words, the turn's end. The rows are the whole
// messages', the same as without the partial lines.

import AgentProtocol
import AgentWrapper
import XCTest

final class PartialMessageTests: XCTestCase {
    /// One turn as Claude Code 2.1 writes it (trimmed of what the wrapper
    /// doesn't read): a thinking block, words, a Bash call and its result,
    /// then a second message's words and the result.
    static let recorded = [
        #"{"type":"stream_event","event":{"type":"message_start","message":{"id":"msg_1","type":"message","role":"assistant","content":[],"model":"replay-model"}},"session_id":"replay-session","parent_tool_use_id":null,"uuid":"u1"}"#,
        #"{"type":"stream_event","event":{"type":"content_block_start","index":0,"content_block":{"type":"thinking","thinking":"","signature":""}},"session_id":"replay-session","parent_tool_use_id":null,"uuid":"u2"}"#,
        #"{"type":"stream_event","event":{"type":"content_block_delta","index":0,"delta":{"type":"thinking_delta","thinking":"The files"}},"session_id":"replay-session","parent_tool_use_id":null,"uuid":"u3"}"#,
        #"{"type":"stream_event","event":{"type":"content_block_stop","index":0},"session_id":"replay-session","parent_tool_use_id":null,"uuid":"u4"}"#,
        #"{"type":"assistant","message":{"id":"msg_1","role":"assistant","content":[{"type":"thinking","thinking":"The files, then.","signature":"sig"}]},"session_id":"replay-session","parent_tool_use_id":null,"uuid":"u5"}"#,
        #"{"type":"stream_event","event":{"type":"content_block_start","index":1,"content_block":{"type":"text","text":""}},"session_id":"replay-session","parent_tool_use_id":null,"uuid":"u6"}"#,
        #"{"type":"stream_event","event":{"type":"content_block_delta","index":1,"delta":{"type":"text_delta","text":"I'll list"}},"session_id":"replay-session","parent_tool_use_id":null,"uuid":"u7"}"#,
        #"{"type":"stream_event","event":{"type":"content_block_delta","index":1,"delta":{"type":"text_delta","text":" them."}},"session_id":"replay-session","parent_tool_use_id":null,"uuid":"u8"}"#,
        #"{"type":"stream_event","event":{"type":"content_block_stop","index":1},"session_id":"replay-session","parent_tool_use_id":null,"uuid":"u9"}"#,
        #"{"type":"assistant","message":{"id":"msg_1","role":"assistant","content":[{"type":"text","text":"I'll list them."}]},"session_id":"replay-session","parent_tool_use_id":null,"uuid":"u10"}"#,
        #"{"type":"stream_event","event":{"type":"content_block_start","index":2,"content_block":{"type":"tool_use","id":"toolu_1","name":"Bash","input":{}}},"session_id":"replay-session","parent_tool_use_id":null,"uuid":"u11"}"#,
        #"{"type":"stream_event","event":{"type":"content_block_delta","index":2,"delta":{"type":"input_json_delta","partial_json":"{\"command\": \"ls\"}"}},"session_id":"replay-session","parent_tool_use_id":null,"uuid":"u12"}"#,
        #"{"type":"stream_event","event":{"type":"content_block_stop","index":2},"session_id":"replay-session","parent_tool_use_id":null,"uuid":"u13"}"#,
        #"{"type":"assistant","message":{"id":"msg_1","role":"assistant","content":[{"type":"tool_use","id":"toolu_1","name":"Bash","input":{"command":"ls"}}]},"session_id":"replay-session","parent_tool_use_id":null,"uuid":"u14"}"#,
        #"{"type":"stream_event","event":{"type":"message_delta","delta":{"stop_reason":"tool_use"}},"session_id":"replay-session","parent_tool_use_id":null,"uuid":"u15"}"#,
        #"{"type":"stream_event","event":{"type":"message_stop"},"session_id":"replay-session","parent_tool_use_id":null,"uuid":"u16"}"#,
        #"{"type":"user","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"toolu_1","content":"a\nb","is_error":false}]},"session_id":"replay-session","parent_tool_use_id":null,"uuid":"u17"}"#,
        #"{"type":"stream_event","event":{"type":"message_start","message":{"id":"msg_2","type":"message","role":"assistant","content":[],"model":"replay-model"}},"session_id":"replay-session","parent_tool_use_id":null,"uuid":"u18"}"#,
        #"{"type":"stream_event","event":{"type":"content_block_start","index":0,"content_block":{"type":"text","text":""}},"session_id":"replay-session","parent_tool_use_id":null,"uuid":"u19"}"#,
        #"{"type":"stream_event","event":{"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"Two files."}},"session_id":"replay-session","parent_tool_use_id":null,"uuid":"u20"}"#,
        #"{"type":"stream_event","event":{"type":"content_block_stop","index":0},"session_id":"replay-session","parent_tool_use_id":null,"uuid":"u21"}"#,
        #"{"type":"assistant","message":{"id":"msg_2","role":"assistant","content":[{"type":"text","text":"Two files."}]},"session_id":"replay-session","parent_tool_use_id":null,"uuid":"u22"}"#,
        #"{"type":"stream_event","event":{"type":"message_stop"},"session_id":"replay-session","parent_tool_use_id":null,"uuid":"u23"}"#,
        #"{"type":"result","subtype":"success","is_error":false,"result":"Two files.","session_id":"replay-session","uuid":"u24"}"#,
    ]

    /// A state in a few words: "idle", "busy", "thinking", "responding",
    /// "tool Bash: ls".
    static func said(_ state: AgentProtocol_V1_EphemeralState) -> String {
        guard state.busy else { return "idle" }
        if let tool = state.tools.last { return "tool " + tool.label }
        if state.thinking { return "thinking" }
        if state.responding { return "responding" }
        return "busy"
    }

    /// `lines` replayed as one turn: the states told from its start, each
    /// change once (a state told again unchanged left out), and the rows
    /// it ended with.
    private func turn(of lines: [String]) async throws -> (states: [String], rows: [AgentProtocol_V1_TranscriptEntry]) {
        let recording = FileManager.default.temporaryDirectory.appendingPathComponent("recording-\(UUID().uuidString.prefix(8)).jsonl")
        try Data(lines.joined(separator: "\n").utf8).write(to: recording)
        defer { try? FileManager.default.removeItem(at: recording) }
        var spec = AgentProtocol_V1_AgentSpec()
        spec.harness = "claude"
        spec.workingDirectory = FileManager.default.temporaryDirectory.path
        var agent = AgentProtocol_V1_AgentID()
        agent.uuid = "partial"
        agent.dispatcherURL = "http://dispatcher"
        let core = AgentCore(agent: agent, spec: spec, launch: HarnessLaunch(executable: FakeClaude.replaying, arguments: [recording.path]))
        let watching = await core.attach()
        try await core.start()
        await core.send(id: "m1", text: "list the files")
        let watch = Task {
            var said: [String] = []
            var began = false
            for await output in watching.changes {
                // From the turn's start: the session's model, said
                // before, may come first.
                guard case .state(let state) = output, began || state.busy else { continue }
                began = true
                let words = Self.said(state)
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
        let rows = await core.entries
        await core.stop(grace: .milliseconds(200))
        return (states, rows)
    }

    func testATurnsStatesComeAsItsBlocksBegin() async throws {
        let (states, rows) = try await turn(of: Self.recorded)
        XCTAssertEqual(states, ["busy", "thinking", "responding", "tool Bash", "tool Bash: ls", "busy", "responding", "idle"])
        let words = rows.map { "\($0.role == .user ? "user" : "agent"): \($0.text.isEmpty ? $0.activities.joined() : $0.text)" }
        XCTAssertEqual(words, ["user: list the files", "agent: I'll list them.", "agent: Bash: ls", "agent: a\nb", "agent: Two files."])
    }

    /// The rows come from the whole messages alone: the same turn without
    /// its partial lines makes the same rows.
    func testTheRowsAreTheWholeMessagesAlone() async throws {
        let partial = try await turn(of: Self.recorded)
        let whole = try await turn(of: Self.recorded.filter { !$0.hasPrefix(#"{"type":"stream_event""#) })
        XCTAssertEqual(partial.rows, whole.rows)
        XCTAssertEqual(whole.states, ["busy", "thinking", "busy", "tool Bash: ls", "busy", "idle"],
                       "without them, as before: thinking from the whole message until its words, and no responding")
    }

    /// A tool's whole message before its block's start (as without the
    /// partial lines) starts it once; a result before a late repeat keeps
    /// it finished.
    func testAToolIsStartedOnceByItsID() async throws {
        let tool = Self.recorded[10], whole = Self.recorded[13], result = Self.recorded[16], end = Self.recorded[23]
        let (states, rows) = try await turn(of: [tool, whole, tool, whole, result, whole, end])
        XCTAssertEqual(states, ["busy", "tool Bash", "tool Bash: ls", "busy", "idle"])
        XCTAssertEqual(rows.filter { $0.id == "toolu_1" }.count, 1)
    }
}
