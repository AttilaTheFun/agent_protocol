// pi's rpc lines as the wrapper reads them (PiLine): the answers to commands,
// the run's events, and the dialogs its own extensions ask.

import AgentProtocol
@testable import AgentWrapper
import XCTest

final class PiLineTests: XCTestCase {
    func read(_ line: String) -> [PiLine] { PiLine.read(line) }

    func testTheSettleIsTheTurnsEndAndNotAgentEnd() {
        XCTAssertEqual(read(#"{"type":"agent_start"}"#), [.event(.agentStart)])
        XCTAssertEqual(read(#"{"type":"agent_settled","aborted":false}"#), [.event(.settled(aborted: false))])
        XCTAssertEqual(read(#"{"type":"agent_settled","aborted":true}"#), [.event(.settled(aborted: true))])
        XCTAssertEqual(read(#"{"type":"agent_end","messages":[],"willRetry":false}"#), [], "a retry can still follow agent_end")
        XCTAssertEqual(read(#"{"type":"turn_end","message":{},"toolResults":[]}"#), [])
    }

    func testTheWordsAndTheThinking() {
        XCTAssertEqual(read(#"{"type":"message_update","assistantMessageEvent":{"type":"text_delta","contentIndex":0,"delta":"Hi"}}"#),
                       [.event(.textDelta("Hi"))])
        XCTAssertEqual(read(#"{"type":"message_update","assistantMessageEvent":{"type":"text_delta","contentIndex":0,"delta":""}}"#), [])
        XCTAssertEqual(read(#"{"type":"message_update","assistantMessageEvent":{"type":"thinking_start","contentIndex":0}}"#),
                       [.event(.thinking(true))])
        XCTAssertEqual(read(#"{"type":"message_update","assistantMessageEvent":{"type":"toolcall_start","id":"c","toolName":"bash"}}"#), [],
                       "a tool comes as tool_execution_start, not as a provider chunk")
        XCTAssertEqual(read(#"{"type":"message_update","assistantMessageEvent":{"type":"error","reason":"aborted","error":"529 overloaded"}}"#), [],
                       "pi turns a provider error into message_start/message_end; an update of that kind is not sent")
    }

    func testAToolCallItsResultAndItsPictures() {
        XCTAssertEqual(read(#"{"type":"tool_execution_start","toolCallId":"c1","toolName":"bash","args":{"command":"ls -la\n--all"}}"#),
                       [.event(.toolStart(id: "c1", name: "bash", label: "bash: ls -la", inputJSON: #"{"command":"ls -la\n--all"}"#))])
        XCTAssertEqual(read(#"{"type":"tool_execution_start","toolCallId":"c2","toolName":"read","args":{"path":"/work/a.txt"}}"#),
                       [.event(.toolStart(id: "c2", name: "read", label: "read: /work/a.txt", inputJSON: #"{"path":"/work/a.txt"}"#))])
        XCTAssertEqual(read(#"{"type":"tool_execution_end","toolCallId":"c1","toolName":"bash","result":{"content":[{"type":"text","text":"a"},{"type":"text","text":"b"}],"details":{}},"isError":false}"#),
                       [.event(.toolEnd(id: "c1", output: .init(id: "result-c1", toolUseID: "c1", text: "a\nb", isError: false)))])
        let failed = read(#"{"type":"tool_execution_end","toolCallId":"c3","toolName":"bash","isError":true}"#)
        XCTAssertEqual(failed, [.event(.toolEnd(id: "c3", output: .init(id: "result-c3", toolUseID: "c3", text: "", isError: true)))])
        guard case .event(.toolEnd(_, let output)) = read(
            #"{"type":"tool_execution_end","toolCallId":"c4","toolName":"read","result":{"content":[{"type":"image","data":"aGk=","mimeType":"image/jpeg"}]}}"#).first
        else { return XCTFail("no result") }
        XCTAssertEqual(output.pictures.map(\.mediaType), ["image/jpeg"])
        XCTAssertEqual(output.pictures.map { String(decoding: $0.data, as: UTF8.self) }, ["hi"])
    }

    func testAMessagesEndAndItsModel() {
        XCTAssertEqual(read(#"{"type":"message_end","message":{"role":"assistant","provider":"anthropic","model":"claude-sonnet-4-20250514","usage":{"totalTokens":1234}}}"#),
                       [.event(.messageEnd(used: 1234, model: "anthropic/claude-sonnet-4-20250514"))])
        XCTAssertEqual(read(#"{"type":"message_end","message":{"role":"user"}}"#), [],
                       "the message a user sends ends the same way, with no usage: not a zero-token reading")
        XCTAssertEqual(read(#"{"type":"message_end","message":{"role":"assistant","usage":{"totalTokens":0}}}"#),
                       [.event(.messageEnd(used: 0, model: nil))], "an assistant's zero is a reading")
    }

    func testCompaction() {
        XCTAssertEqual(read(#"{"type":"compaction_start","reason":"threshold"}"#), [.event(.compactionStart)])
        XCTAssertEqual(read(#"{"type":"compaction_end","reason":"threshold","result":{"tokensBefore":150000,"estimatedTokensAfter":32000},"aborted":false,"willRetry":false}"#),
                       [.event(.compactionEnd(before: 150_000, after: 32_000))])
        XCTAssertEqual(read(#"{"type":"compaction_end","reason":"threshold","aborted":true,"willRetry":false}"#),
                       [.event(.compactionEnd(before: 0, after: nil))], "a compaction that was abandoned says no size")
    }

    func testTheAnswersToCommands() {
        XCTAssertEqual(read(#"{"id":"1","type":"response","command":"get_state","success":true,"data":{"sessionId":"s1","thinkingLevel":"high","model":{"provider":"anthropic","id":"claude-sonnet-4-20250514","contextWindow":200000}}}"#),
                       [.reply(.init(id: "1", command: "get_state", success: true, error: nil, sessionID: "s1",
                                     model: "anthropic/claude-sonnet-4-20250514", contextWindow: 200_000,
                                     thinkingLevel: "high", disposition: nil))])
        XCTAssertEqual(read(#"{"id":"2","type":"response","command":"prompt","success":true,"data":{"disposition":"handled"}}"#),
                       [.reply(.init(id: "2", command: "prompt", success: true, disposition: "handled"))])
        XCTAssertEqual(read(#"{"id":"3","type":"response","command":"set_model","success":false,"error":"Model not found: a/b"}"#),
                       [.reply(.init(id: "3", command: "set_model", success: false, error: "Model not found: a/b"))])
        XCTAssertEqual(read(#"{"type":"response","command":"parse","success":false,"error":"Failed to parse command"}"#),
                       [.reply(.init(id: nil, command: "parse", success: false, error: "Failed to parse command"))])
        XCTAssertEqual(read(#"{"id":"4","type":"response","command":"set_model","success":true,"data":{"provider":"z-ai","id":"glm-5","contextWindow":128000}}"#),
                       [.reply(.init(id: "4", command: "set_model", success: true, model: "z-ai/glm-5", contextWindow: 128_000))],
                       "set_model's answer is the model itself")
        XCTAssertEqual(read(#"{"id":"5","type":"response","command":"fork","success":true,"data":{"cancelled":true}}"#),
                       [.reply(.init(id: "5", command: "fork", success: true, cancelled: true))],
                       "a fork an extension cancelled is still a success, and says so")
        XCTAssertEqual(read(#"{"id":"6","type":"response","command":"fork","success":true,"data":{"text":"the prompt","cancelled":false}}"#),
                       [.reply(.init(id: "6", command: "fork", success: true, cancelled: false))])
    }

    func testTheDialogsAndTheLevelPiTook() {
        XCTAssertEqual(read(#"{"type":"extension_ui_request","id":"d1","method":"confirm","title":"Allow?"}"#),
                       [.dialog(.init(id: "d1", method: "confirm", title: "Allow?"))])
        XCTAssertEqual(read(#"{"type":"extension_ui_request","id":"d5","method":"confirm","title":"Visor: allow bash?","message":"rm -rf build","timeout":5000}"#),
                       [.dialog(.init(id: "d5", method: "confirm", title: "Visor: allow bash?", message: "rm -rf build"))],
                       "the gate's approval, with what it is about")
        XCTAssertEqual(read(#"{"type":"extension_ui_request","id":"d2","method":"select","title":"Pick"}"#),
                       [.dialog(.init(id: "d2", method: "select", title: "Pick"))],
                       "an extension's select waits on an answer too")
        XCTAssertEqual(read(#"{"type":"extension_ui_request","id":"d3","method":"input","title":"Type"}"#),
                       [.dialog(.init(id: "d3", method: "input", title: "Type"))], "and its input")
        XCTAssertEqual(read(#"{"type":"extension_ui_request","id":"d4","method":"editor","title":"Edit"}"#),
                       [.dialog(.init(id: "d4", method: "editor", title: "Edit"))], "and its editor")
        XCTAssertEqual(read(#"{"type":"extension_ui_request","id":"d2","method":"setStatus","status":"working"}"#), [],
                       "only the dialogs wait on an answer")
        XCTAssertEqual(read(#"{"type":"thinking_level_changed","level":"low"}"#), [.event(.thinkingLevel("low"))])
        XCTAssertEqual(read(#"{"type":"extension_error","extensionPath":"/x/y/todo.ts","event":"tool_call","error":"boom"}"#),
                       [.event(.extensionError("todo.ts: boom"))])
        XCTAssertEqual(read(#"{"type":"auto_retry_end","success":true,"attempt":2}"#), [],
                       "the retry's end is not where a failure is told; the agent_end after it is")
    }

    /// The gate's approval as the wrapper asks it: the tool out of the title
    /// it was asked with ("Visor: allow bash?"), and the command or file out of
    /// the message; another extension's confirm is its own title.
    func testTheApprovalADialogAsks() {
        let gate = PiClient.approval(.init(id: "d1", method: "confirm", title: "Visor: allow bash?", message: "rm -rf build"))
        XCTAssertEqual(gate.tool, "bash")
        XCTAssertEqual(gate.summary, "rm -rf build")
        let edit = PiClient.approval(.init(id: "d2", method: "confirm", title: "Visor: allow edit?",
                                           message: "/work/Sources/A.swift\nand more"))
        XCTAssertEqual(edit.tool, "edit")
        XCTAssertEqual(edit.summary, "/work/Sources/A.swift", "a line of it, as every summary is")
        let mcp = PiClient.approval(.init(id: "d3", method: "confirm", title: "Visor: allow mcp__visor__approve?",
                                          message: "mcp__visor__approve"))
        XCTAssertEqual(mcp.tool, "mcp__visor__approve")
        let other = PiClient.approval(.init(id: "d4", method: "confirm", title: "Clear session?", message: "All messages will be lost."))
        XCTAssertEqual(other.tool, "Clear session?", "another extension's confirm has no tool to name")
        XCTAssertEqual(other.summary, "All messages will be lost.")
        let bare = PiClient.approval(.init(id: "d5", method: "confirm"))
        XCTAssertEqual(bare.tool, "confirm", "nothing to name it by, so the method is")
        XCTAssertEqual(bare.summary, "")
    }

    /// A provider's refusal after an accepted prompt: pi's only carrier is the
    /// assistant message that ended the run, `stopReason: "error"`.
    func testAnAgentEndWhoseLastMessageFailedIsAFailure() {
        XCTAssertEqual(read(#"{"type":"agent_end","willRetry":false,"messages":[{"role":"user","content":"go"},{"role":"assistant","stopReason":"error","errorMessage":"401: Incorrect API key provided: dummy","content":[],"usage":{"totalTokens":0}}]}"#),
                       [.event(.failure("401: Incorrect API key provided: dummy"))],
                       "the provider's words, told")
        XCTAssertEqual(read(#"{"type":"agent_end","willRetry":false,"messages":[{"role":"assistant","stopReason":"aborted","errorMessage":"Request was aborted"}]}"#), [],
                       "an abort is the interrupt's, not a failure")
        XCTAssertEqual(read(#"{"type":"agent_end","willRetry":true,"messages":[{"role":"assistant","stopReason":"error","errorMessage":"503: overloaded"}]}"#), [],
                       "a retry may still succeed; the last end says whether it did")
        XCTAssertEqual(read(#"{"type":"agent_end","willRetry":false,"messages":[{"role":"assistant","stopReason":"stop"}]}"#), [],
                       "a normal end says nothing")
        XCTAssertEqual(read(#"{"type":"agent_end","willRetry":false,"messages":[{"role":"assistant","stopReason":"error"}]}"#),
                       [.event(.failure("the provider refused the request"))],
                       "a failure with no words still ends as one")
    }

    func testWhatItDoesntKnowMeansNothing() {
        XCTAssertEqual(read(""), [])
        XCTAssertEqual(read("not json"), [])
        XCTAssertEqual(read(#"{"type":"something_new","x":1}"#), [])
    }

    func testALabelIsTheCallsNameAndWhatItIsAbout() {
        XCTAssertEqual(PiLine.label(name: "bash", arguments: ["command": "swift build"]), "bash: swift build")
        XCTAssertEqual(PiLine.label(name: "bash", arguments: ["timeout": "5", "alpha": "later"]), "bash: later",
                       "its first string in key order, when no field names it")
        XCTAssertEqual(PiLine.label(name: "custom", arguments: [String: Any]()), "custom")
        XCTAssertEqual(PiLine.label(name: "custom", arguments: nil), "custom")
    }
}
