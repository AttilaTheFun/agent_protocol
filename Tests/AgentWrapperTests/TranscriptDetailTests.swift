// A row's detail, as a driver builds its rows from it: Claude's whole
// lines (recorded from Claude Code's stream JSON) and Codex's items give
// each row its message, the thinking before it, a call's input, and a
// result's words and pictures, within their limits; the pictures go up to
// the driver in pieces before the rows that name them, and a connection's
// first rows in messages of about 1 MiB.

import AgentProtocol
@testable import AgentWrapper
import XCTest

final class TranscriptDetailTests: XCTestCase {
    /// A 3×2 PNG, red.
    static let png = "iVBORw0KGgoAAAANSUhEUgAAAAMAAAACCAIAAAASFvFNAAAAEElEQVR4nGP4z8AAQQxwFgBB0gX7h/C5SAAAAABJRU5ErkJggg=="
    static let pngDigest = "074522f5bcd75c5832b201d72d7286411c8e1a5bf6d73a3d779e606c24e68789"

    /// A turn as Claude Code 2.1 writes it in stream JSON, without its
    /// partial lines (trimmed of what the wrapper doesn't read): it thinks,
    /// says a few words and reads a picture, whose result carries it; then
    /// thinks again, runs a command whose output is long, and replies. A
    /// subagent's words and result between, which are its own.
    static let recorded = [
        #"{"type":"assistant","message":{"id":"msg_1","role":"assistant","content":[{"type":"thinking","thinking":"A look at the picture first.","signature":"sig"}]},"session_id":"replay-session","parent_tool_use_id":null,"uuid":"a1"}"#,
        #"{"type":"assistant","message":{"id":"msg_1","role":"assistant","content":[{"type":"text","text":"Let me look at it."}]},"session_id":"replay-session","parent_tool_use_id":null,"uuid":"a2"}"#,
        #"{"type":"assistant","message":{"id":"msg_1","role":"assistant","content":[{"type":"tool_use","id":"toolu_read","name":"Read","input":{"file_path":"/work/shots/red.png"}}]},"session_id":"replay-session","parent_tool_use_id":null,"uuid":"a3"}"#,
        #"{"type":"user","message":{"role":"user","content":[{"tool_use_id":"toolu_read","type":"tool_result","content":[{"type":"image","source":{"type":"base64","media_type":"image/png","data":"\#(png)"}}]}]},"session_id":"replay-session","parent_tool_use_id":null,"uuid":"u1"}"#,
        #"{"type":"assistant","message":{"id":"msg_sub","role":"assistant","content":[{"type":"text","text":"A subagent's words."}]},"session_id":"replay-session","parent_tool_use_id":"toolu_task","uuid":"s1"}"#,
        #"{"type":"user","message":{"role":"user","content":[{"tool_use_id":"toolu_sub","type":"tool_result","content":"its own"}]},"session_id":"replay-session","parent_tool_use_id":"toolu_task","uuid":"s2"}"#,
        #"{"type":"assistant","message":{"id":"msg_2","role":"assistant","content":[{"type":"thinking","thinking":"It is red.","signature":"sig"}]},"session_id":"replay-session","parent_tool_use_id":null,"uuid":"a4"}"#,
        #"{"type":"assistant","message":{"id":"msg_2","role":"assistant","content":[{"type":"redacted_thinking","data":"…"}]},"session_id":"replay-session","parent_tool_use_id":null,"uuid":"a5"}"#,
        #"{"type":"assistant","message":{"id":"msg_2","role":"assistant","content":[{"type":"tool_use","id":"toolu_bash","name":"Bash","input":{"command":"seq 2000","description":"Count"}}]},"session_id":"replay-session","parent_tool_use_id":null,"uuid":"a6"}"#,
        #"{"type":"user","message":{"role":"user","content":[{"tool_use_id":"toolu_bash","type":"tool_result","content":"LONG","is_error":true}]},"session_id":"replay-session","parent_tool_use_id":null,"uuid":"u2"}"#,
        #"{"type":"assistant","message":{"id":"msg_3","role":"assistant","content":[{"type":"text","text":"A red picture."}]},"session_id":"replay-session","parent_tool_use_id":null,"uuid":"a7"}"#,
        #"{"type":"result","subtype":"success","is_error":false,"result":"A red picture.","session_id":"replay-session","uuid":"r1"}"#,
    ]

    /// The long output: the numbers 1 to 2000, a line each (8,892 characters).
    static let long = (1...2000).map(String.init).joined(separator: "\n")

    /// `lines` replayed as one turn of a Claude agent: its core once the
    /// turn has ended.
    private func claudeTurn(_ lines: [String]) async throws -> AgentCore {
        let recording = FileManager.default.temporaryDirectory.appendingPathComponent("detail-\(UUID().uuidString.prefix(8)).jsonl")
        try Data(lines.joined(separator: "\n").utf8).write(to: recording)
        defer { try? FileManager.default.removeItem(at: recording) }
        var spec = AgentProtocol_V1_AgentSpec()
        spec.harness = "claude"
        spec.workingDirectory = FileManager.default.temporaryDirectory.path
        var agent = AgentProtocol_V1_AgentID()
        agent.uuid = "detail"
        agent.dispatcherURL = "http://dispatcher"
        let core = AgentCore(agent: agent, spec: spec, launch: HarnessLaunch(executable: FakeClaude.replaying, arguments: [recording.path]))
        try await core.start()
        await core.send(id: "m1", text: "what is in the picture?")
        let until = Date().addingTimeInterval(10)
        while Date() < until {
            let state = await core.state
            if !state.busy, await core.entries.count > 1 { return core }
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTFail("the turn didn't end in time")
        return core
    }

    func testClaudesRowsCarryTheirDetail() async throws {
        let lines = Self.recorded.map { $0.replacingOccurrences(of: #""content":"LONG""#, with: #""content":"\#(Self.long.replacingOccurrences(of: "\n", with: "\\n"))""#) }
        let core = try await claudeTurn(lines)
        let rows = await core.entries
        await core.stop(grace: .milliseconds(200))
        XCTAssertEqual(rows.map(\.id), ["m1", "msg_1-1", "toolu_read", "u1", "toolu_bash", "u2", "msg_3-0"],
                       "each block by its message and place, each result by its line, no subagent's")

        let words = rows[1]
        XCTAssertEqual(words.messageID, "msg_1")
        XCTAssertEqual(words.text, "Let me look at it.")
        XCTAssertEqual(words.thinking, "A look at the picture first.", "the thinking before it, on its row")

        let read = rows[2]
        XCTAssertEqual(read.messageID, "msg_1")
        XCTAssertEqual(read.activities, ["Read: /work/shots/red.png"])
        XCTAssertEqual(read.toolUse.id, "toolu_read")
        XCTAssertEqual(read.toolUse.name, "Read")
        XCTAssertEqual(read.toolUse.inputJson, #"{"file_path":"/work/shots/red.png"}"#)
        XCTAssertEqual(read.thinking, "")

        let picture = rows[3]
        XCTAssertEqual(picture.role, .tool)
        XCTAssertEqual(picture.toolName, "tool_result")
        XCTAssertEqual(picture.messageID, "")
        XCTAssertEqual(picture.toolResult.toolUseID, "toolu_read")
        XCTAssertFalse(picture.toolResult.isError)
        XCTAssertEqual(picture.images.map(\.digest), [Self.pngDigest])
        XCTAssertEqual(picture.images.map(\.mediaType), ["image/png"])
        XCTAssertEqual(picture.images.map(\.size), [73])
        XCTAssertEqual(picture.images.map(\.name), ["red.png"], "named by the file its Read read")

        let bash = rows[4]
        XCTAssertEqual(bash.id, "toolu_bash")
        XCTAssertEqual(bash.messageID, "msg_2")
        XCTAssertEqual(bash.thinking, "It is red.", "a redacted block adds nothing")
        XCTAssertEqual(bash.activities, ["Bash: seq 2000"])

        let output = rows[5]
        XCTAssertEqual(output.text, String(Self.long.prefix(400)), "the row's own text: what a transcript shows")
        XCTAssertEqual(output.toolResult.text, String(Self.long.prefix(4000)))
        XCTAssertTrue(output.toolResult.truncated)
        XCTAssertEqual(output.toolResult.size, Int64(Self.long.utf8.count))
        XCTAssertTrue(output.toolResult.isError)
        XCTAssertEqual(rows[6].text, "A red picture.")

        // Its picture's bytes, for the driver, whole in one piece.
        let parts = await core.parts(of: picture.images[0])
        XCTAssertEqual(parts.count, 1)
        XCTAssertEqual(parts.first?.data, Data(base64Encoded: Self.png))
        XCTAssertEqual(parts.first?.offset, 0)
        XCTAssertEqual(parts.first?.name, "red.png")
    }

    /// The pictures go up before the rows that name them, each once on a
    /// connection; a large one in pieces of 1 MiB; and many rows in
    /// messages of about 1 MiB.
    func testPicturesGoUpInPiecesBeforeTheirRows() async throws {
        let core = try await claudeTurn(Self.recorded)
        let rows = await core.entries
        await core.stop(grace: .milliseconds(200))
        var sent = Set<String>()
        let messages = await DriverLink.messages(for: rows + [rows[3]], core: core, sent: &sent)
        let kinds = messages.map { message -> String in
            switch message.message {
            case .image(let part): "image \(part.digest.prefix(6))"
            case .entries(let rows): "rows " + rows.entries.map(\.id).joined(separator: ",")
            default: "other"
            }
        }
        XCTAssertEqual(kinds, ["rows m1,msg_1-1,toolu_read", "image 074522", "rows u1,toolu_bash,u2,msg_3-0,u1"],
                       "the picture before its row, and once")
        let again = await DriverLink.messages(for: [rows[3]], core: core, sent: &sent)
        XCTAssertEqual(again.count, 1, "sent already on this connection: the row alone")

        // A 2.5 MiB picture: three pieces, in order, whole again.
        let big = Data((0..<(5 * 512 * 1024)).map { UInt8(truncatingIfNeeded: $0 &* 31) })
        let picture = TranscriptDetail.Picture(data: big, mediaType: "image/png")
        let reference = TranscriptDetail.reference(picture, name: "")
        let pieces = TranscriptDetail.parts(picture, reference: reference)
        XCTAssertEqual(pieces.map(\.offset), [0, 1_048_576, 2_097_152])
        XCTAssertEqual(pieces.map(\.data.count), [1_048_576, 1_048_576, 524_288])
        XCTAssertEqual(pieces.reduce(Data()) { $0 + $1.data }, big)
        XCTAssertTrue(pieces.allSatisfy { $0.digest == SHA256.hex(big) && $0.size == Int64(big.count) })

        // 300 rows of 10 KB: in messages of about 1 MiB, none much more.
        let many = (0..<300).map { index in
            AgentProtocol_V1_TranscriptEntry.with { $0.id = "r\(index)"; $0.role = .assistant; $0.thinking = String(repeating: "t", count: 10_000) }
        }
        var none = Set<String>()
        let batches = await DriverLink.messages(for: many, core: core, sent: &none)
        XCTAssertEqual(batches.count, 3)
        XCTAssertEqual(batches.flatMap { message -> [String] in
            guard case .entries(let rows) = message.message else { return [] }
            return rows.entries.map(\.id)
        }, many.map(\.id), "every row, in order")
        for batch in batches {
            let bytes: [UInt8] = try batch.serializedBytes()
            XCTAssertLessThan(bytes.count, TranscriptDetail.batchLimit + 11_000)
        }
    }

    func testATooLongInputIsCutAndStaysJSON() throws {
        let short = TranscriptDetail.Input(["command": "ls"])
        XCTAssertEqual(short, .init(json: #"{"command":"ls"}"#))
        let long = TranscriptDetail.Input(["file_path": "/work/a.txt", "content": String(repeating: "x", count: 40_000)])
        XCTAssertTrue(long.shortened)
        XCTAssertLessThanOrEqual(long.json.utf8.count, TranscriptDetail.inputLimit)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(long.json.utf8)) as? [String: Any])
        XCTAssertEqual(object["file_path"] as? String, "/work/a.txt", "what a label shows is kept")
        XCTAssertEqual((object["content"] as? String)?.count, 1025)
        let many = TranscriptDetail.Input(["lines": (0..<100).map { _ in String(repeating: "y", count: 2_000) }])
        XCTAssertTrue(many.shortened)
        XCTAssertLessThanOrEqual(many.json.utf8.count, TranscriptDetail.inputLimit)
        XCTAssertEqual(TranscriptDetail.Input(["lines": (0..<1000).map { _ in String(repeating: "z", count: 200) }]), .init(json: "{}", shortened: true))
    }

    func testThinkingIsCutAtItsLimit() {
        XCTAssertEqual(TranscriptDetail.thinking(String(repeating: "a", count: 20_000)).count, TranscriptDetail.thinkingLimit)
        XCTAssertEqual(TranscriptDetail.thinking("short"), "short")
    }

    func testSHA256() {
        XCTAssertEqual(SHA256.hex(Data("abc".utf8)), "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
        XCTAssertEqual(SHA256.hex(Data()), "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855")
        XCTAssertEqual(SHA256.hex(Data(base64Encoded: Self.png)!), Self.pngDigest)
    }
}
