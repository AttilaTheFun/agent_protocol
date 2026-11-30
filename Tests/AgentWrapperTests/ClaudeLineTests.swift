// Claude Code's stream JSON, read as what it means: the session, words,
// tool calls begun and finished, and a turn's end; anything else nothing.

import AgentWrapper
import XCTest

final class ClaudeLineTests: XCTestCase {
    func testTheLinesItKnows() {
        XCTAssertEqual(ClaudeLine.read(#"{"type":"system","subtype":"init","session_id":"s1","model":"claude-opus"}"#),
                       [.started(sessionID: "s1", model: "claude-opus")])
        XCTAssertEqual(ClaudeLine.read(#"{"type":"assistant","message":{"id":"m","content":[{"type":"thinking","thinking":"…"},{"type":"text","text":"Hi"},{"type":"tool_use","id":"t1","name":"Bash","input":{"command":"ls -la"}}]}}"#),
                       [.thinking(message: "m", text: "…"), .text(message: "m", text: "Hi"),
                        .toolStarted(id: "t1", name: "Bash", label: "Bash: ls -la", message: "m", input: .init(json: #"{"command":"ls -la"}"#))])
        XCTAssertEqual(ClaudeLine.read(#"{"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"t1","content":"x"}]},"uuid":"u1"}"#),
                       [.toolFinished(id: "t1"), .toolResult(.init(id: "u1", toolUseID: "t1", text: "x", isError: false))])
        XCTAssertEqual(ClaudeLine.read(#"{"type":"result","subtype":"success","is_error":false,"result":"Hi"}"#), [.turnEnded(error: nil)])
        XCTAssertEqual(ClaudeLine.read(#"{"type":"result","subtype":"error_max_turns","is_error":true}"#), [.turnEnded(error: "error_max_turns")])
    }

    /// With --include-partial-messages: a block's start, as it begins; its
    /// deltas, its end and the message's own events say nothing, and a
    /// subagent's blocks are its own.
    func testABlocksStartIsKnownAsItBegins() {
        func event(_ event: String, parent: String = "null") -> String {
            #"{"type":"stream_event","event":"# + event + #","session_id":"s1","parent_tool_use_id":"# + parent + #","uuid":"u"}"#
        }
        XCTAssertEqual(ClaudeLine.read(event(#"{"type":"content_block_start","index":0,"content_block":{"type":"thinking","thinking":"","signature":""}}"#)),
                       [.blockStarted(.thinking)])
        XCTAssertEqual(ClaudeLine.read(event(#"{"type":"content_block_start","index":1,"content_block":{"type":"text","text":""}}"#)),
                       [.blockStarted(.text)])
        XCTAssertEqual(ClaudeLine.read(event(#"{"type":"content_block_start","index":2,"content_block":{"type":"tool_use","id":"toolu_1","name":"Bash","input":{}}}"#)),
                       [.blockStarted(.toolUse(id: "toolu_1", name: "Bash"))])
        for quiet in [#"{"type":"message_start","message":{"id":"msg_1","content":[]}}"#,
                      #"{"type":"content_block_delta","index":1,"delta":{"type":"text_delta","text":"Hi"}}"#,
                      #"{"type":"content_block_delta","index":2,"delta":{"type":"input_json_delta","partial_json":"{\"command\""}}"#,
                      #"{"type":"content_block_stop","index":1}"#,
                      #"{"type":"message_delta","delta":{"stop_reason":"tool_use"}}"#,
                      #"{"type":"message_stop"}"#] {
            XCTAssertEqual(ClaudeLine.read(event(quiet)), [], quiet)
        }
        XCTAssertEqual(ClaudeLine.read(event(#"{"type":"content_block_start","index":0,"content_block":{"type":"text","text":""}}"#,
                                             parent: #""toolu_task""#)), [], "a subagent's words aren't the turn's")
    }

    func testAnythingElseIsNothing() {
        XCTAssertEqual(ClaudeLine.read("not json"), [])
        XCTAssertEqual(ClaudeLine.read(#"{"type":"stream_event"}"#), [])
    }

    func testARequestsTokensAreTheContextAndACompactionSaysWhatItHeld() {
        let assistant = #"{"type":"assistant","message":{"id":"m","content":[{"type":"text","text":"ok"}],"#
            + #""usage":{"input_tokens":4,"cache_creation_input_tokens":96,"cache_read_input_tokens":917400}}}"#
        XCTAssertEqual(ClaudeLine.read(assistant), [.context(used: 917_500), .text(message: "m", text: "ok")])
        let subagent = #"{"type":"assistant","parent_tool_use_id":"toolu_task","message":{"id":"s","content":[],"usage":{"input_tokens":5}}}"#
        XCTAssertEqual(ClaudeLine.read(subagent), [], "a subagent's context is its own")
        let boundary = #"{"type":"system","subtype":"compact_boundary","compact_metadata":{"trigger":"manual","pre_tokens":918000,"post_tokens":15784}}"#
        XCTAssertEqual(ClaudeLine.read(boundary), [.compacted(before: 918_000, after: 15_784)])
        let unsized = #"{"type":"system","subtype":"compact_boundary","compact_metadata":{"trigger":"auto","pre_tokens":918000}}"#
        XCTAssertEqual(ClaudeLine.read(unsized), [.compacted(before: 918_000, after: nil)])
        XCTAssertEqual(ClaudeLine.read(#"{"type":"system","subtype":"compact_boundary"}"#), [.compacted(before: 0, after: nil)])
    }

    func testAUserTurnIsOneLineOfStreamJSON() throws {
        let line = ClaudeLine.userTurn("Hello\nthere")
        XCTAssertFalse(line.contains("\n"))
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any])
        XCTAssertEqual(object["type"] as? String, "user")
        XCTAssertEqual((object["message"] as? [String: Any])?["content"] as? String, "Hello\nthere")
    }
}
