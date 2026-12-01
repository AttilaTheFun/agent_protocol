// A question on the side (DriverMessage.side_question, AgentCore.askSide),
// answered from the conversation without touching it: Claude's
// `side_question` control request, with the questions asked before and
// their answers as its history; Codex's ephemeral, read-only copy of the
// thread, a turn of its own there whose last message is the answer, the
// copy let go after. No turn of the session's begins.

import AgentProtocol
import AgentWrapper
import XCTest

final class SideQuestionTests: XCTestCase {
    /// A stand-in for Claude Code that answers a side question with its
    /// words and how many were asked before it; each line it is sent is
    /// kept in the file its first argument names.
    static let script = #"""
    import json, sys
    record = open(sys.argv[1], "a")
    def say(line):
        print(json.dumps(line), flush=True)
    for line in sys.stdin:
        record.write(line)
        record.flush()
        message = json.loads(line)
        if message.get("type") == "control_request" and message["request"].get("subtype") == "side_question":
            asked = message["request"]
            say({"type": "control_response", "response": {"subtype": "success", "request_id": message["request_id"],
                 "response": {"response": "On the side: %s (after %d)" % (asked["question"], len(asked.get("history", [])))}}})
    """#

    static let path = FakeClaude.write(script)

    /// The side answers told, until `count` have come or ten seconds pass.
    static func answers(_ changes: AsyncStream<WrapperOutput>, count: Int) async -> [AgentProtocol_V1_SideAnswer] {
        let watch = Task {
            var told: [AgentProtocol_V1_SideAnswer] = []
            for await output in changes {
                guard case .sideAnswer(let answer) = output else { continue }
                told.append(answer)
                if told.count == count { break }
            }
            return told
        }
        let timeout = Task {
            try await Task.sleep(for: .seconds(10))
            watch.cancel()
        }
        let told = await watch.value
        timeout.cancel()
        return told
    }

    static func question(_ id: String, _ words: String, earlier: [(String, String)] = []) -> AgentProtocol_V1_SideQuestion {
        .with { asked in
            asked.id = id
            asked.question = words
            asked.earlier = earlier.map { pair in .with { $0.question = pair.0; $0.answer = pair.1 } }
        }
    }

    func testClaudeAnswersOnTheSideWithItsHistory() async throws {
        let record = FileManager.default.temporaryDirectory.appendingPathComponent("side-\(UUID().uuidString.prefix(8)).jsonl")
        defer { try? FileManager.default.removeItem(at: record) }
        var spec = AgentProtocol_V1_AgentSpec()
        spec.harness = "claude"
        spec.workingDirectory = FileManager.default.temporaryDirectory.path
        var agent = AgentProtocol_V1_AgentID()
        agent.uuid = "side"
        agent.dispatcherURL = "http://dispatcher"
        let core = AgentCore(agent: agent, spec: spec, launch: HarnessLaunch(executable: Self.path, arguments: [record.path]))
        let changes = await core.attach().changes
        try await core.start()
        await core.askSide(Self.question("q1", "what's left?"))
        await core.askSide(Self.question("q2", "and after that?", earlier: [("what's left?", "Two things.")]))
        let told = await Self.answers(changes, count: 2)
        XCTAssertEqual(told.map(\.id), ["q1", "q2"])
        XCTAssertEqual(told.map(\.answer), ["On the side: what's left? (after 0)", "On the side: and after that? (after 1)"])
        XCTAssertTrue(told.allSatisfy { $0.failure.isEmpty })
        let busy = await core.state.busy
        XCTAssertFalse(busy, "no turn of the session's")
        let sent = try String(contentsOf: record, encoding: .utf8).split(separator: "\n").compactMap {
            (try? JSONSerialization.jsonObject(with: Data($0.utf8))) as? [String: Any]
        }
        let second = try XCTUnwrap(sent.last?["request"] as? [String: Any])
        XCTAssertEqual(second["subtype"] as? String, "side_question")
        XCTAssertEqual((second["history"] as? [[String: String]]) ?? [], [["question": "what's left?", "response": "Two things."]])
        await core.stop(grace: .milliseconds(200))
    }

    func testAnEchoAgentAnswersAtOnce() async throws {
        var spec = AgentProtocol_V1_AgentSpec()
        spec.harness = "echo"
        spec.workingDirectory = FileManager.default.temporaryDirectory.path
        var agent = AgentProtocol_V1_AgentID()
        agent.uuid = "side-echo"
        agent.dispatcherURL = "http://dispatcher"
        let core = AgentCore(agent: agent, spec: spec, launch: .echo)
        let changes = await core.attach().changes
        try await core.start()
        await core.askSide(Self.question("e1", "hello"))
        let told = await Self.answers(changes, count: 1)
        XCTAssertEqual(told.first?.answer, "echo: hello")
        await core.stop(grace: .milliseconds(200))
    }
}

extension CodexHarnessTests {
    func testCodexAnswersOnTheSideOnACopyOfTheThread() async throws {
        let side = [
            #"{"method":"turn/started","params":{"threadId":"$THREAD","turn":{"id":"$TURN","items":[],"status":"inProgress"}}}"#,
            #"{"method":"item/completed","params":{"threadId":"$THREAD","turnId":"$TURN","item":{"type":"agentMessage","id":"side_msg","text":"Two files are left.","phase":"final_answer"}}}"#,
            #"{"method":"turn/completed","params":{"threadId":"$THREAD","turn":{"id":"$TURN","items":[],"status":"completed","error":null}}}"#,
        ]
        let run = try await run([Self.turn], side: side)
        await run.core.send(id: "m1", text: "list the files")
        _ = await states(of: run)
        let rowsBefore = await run.core.entries.count
        let changes = await run.core.attach().changes
        await run.core.askSide(SideQuestionTests.question("q1", "what's left?", earlier: [("first?", "a")]))
        let told = await SideQuestionTests.answers(changes, count: 1)
        XCTAssertEqual(told.first?.id, "q1")
        XCTAssertEqual(told.first?.answer, "Two files are left.")
        let rowsAfter = await run.core.entries.count
        XCTAssertEqual(rowsAfter, rowsBefore, "the session's rows untouched: the answer is the side's")

        let fork = try XCTUnwrap(run.sent("thread/fork").first?["params"] as? [String: Any])
        XCTAssertEqual(fork["threadId"] as? String, "01a22a57-ed69-7960-ab41-03c605280d5b", "a copy of the session's thread")
        XCTAssertEqual(fork["ephemeral"] as? Bool, true)
        XCTAssertEqual(fork["sandbox"] as? String, "read-only")
        let asked = try run.sent("turn/start").compactMap { $0["params"] as? [String: Any] }.last
        XCTAssertEqual(asked?["threadId"] as? String, "fork-1")
        let text = ((asked?["input"] as? [[String: Any]])?.first?["text"] as? String) ?? ""
        XCTAssertTrue(text.hasPrefix("Asked on the side before this:") && text.hasSuffix("Now: what's left?"), text)
        for _ in 0..<50 where try run.sent("thread/unsubscribe").isEmpty { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(try run.sent("thread/unsubscribe").first?["params"] as? [String: String], ["threadId": "fork-1"], "the copy let go")
        await run.core.stop(grace: .milliseconds(200))
    }
}
