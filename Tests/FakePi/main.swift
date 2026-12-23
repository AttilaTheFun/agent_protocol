// fake-pi: a stand-in for `pi --mode rpc` in the wrapper's tests, JSONL a
// line on stdio, played from a script, as Visor's fake-claude plays Claude
// Code's. After pi's own arguments (--mode rpc, --session-id …) it takes the
// script's path and a log's: every line it is sent is kept in the log, for a
// test to read.
//
// The script is a JSON object:
// - `disposition`, optional: what a `prompt` answers with ("started" without;
//   "handled" is one pi takes as a command of its own, so no run begins);
// - `refuses_prompt`, optional: the error a `prompt` is refused with
//   (`success: false`, so no run begins and none settles);
// - `clamps_to`, optional: the level `set_thinking_level` reports as taken
//   (pi clamps it to what the model supports);
// - `on_prompt`, `on_abort`, `on_model`, `on_get_state`, `on_response`,
//   optional: the lines played after each of those commands, `$ID` and
//   `$SESSION` replaced. `on_response` is played when an
//   `extension_ui_response` arrives (the gate's dialog answered or
//   cancelled), so a script can wait on the answer before it goes on. A
//   line that is `{"hang": true}` leaves the command under way: nothing more
//   is played until the next command.
//
// Every command is answered: `get_state` with the session it was launched
// with (its `--session-id`), the model it runs and the window it has;
// `prompt` with its disposition; anything else with success and no data.
// `--version` alone is answered with a version the wrapper drives.

import Foundation

struct FakePi {
    let script: [String: Any]
    let log: FileHandle
    let session: String

    init(script path: String, log logPath: String, session: String) throws {
        script = try JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: path))) as? [String: Any] ?? [:]
        if !FileManager.default.fileExists(atPath: logPath) { _ = FileManager.default.createFile(atPath: logPath, contents: nil) }
        log = try FileHandle(forWritingTo: URL(fileURLWithPath: logPath))
        log.seekToEndOfFile()
        self.session = session
    }

    func say(_ object: [String: Any]) {
        say(Self.encode(object))
    }

    func say(_ text: String) {
        FileHandle.standardOutput.write(Data((text + "\n").utf8))
    }

    static func encode(_ value: Any) -> String {
        let data = (try? JSONSerialization.data(withJSONObject: value, options: [.withoutEscapingSlashes, .sortedKeys])) ?? Data()
        return String(decoding: data, as: UTF8.self)
    }

    /// The lines a script holds for `key`, played under `id`.
    func play(_ key: String, id: String) {
        for case let line as [String: Any] in script[key] as? [Any] ?? [] {
            if line["hang"] as? Bool == true { return }
            say(Self.encode(line).replacingOccurrences(of: "$ID", with: id).replacingOccurrences(of: "$SESSION", with: session))
        }
    }

    func handle(_ command: [String: Any]) {
        let type = command["type"] as? String ?? ""
        let id = command["id"] as? String ?? ""
        switch type {
        case "get_state" where script["on_get_state"] != nil:
            play("on_get_state", id: id)
        case "get_state":
            say(#"{"id":"\#(id)","type":"response","command":"get_state","success":true,"data":{"sessionId":"\#(session)","model":{"provider":"anthropic","id":"claude-sonnet-4-20250514","contextWindow":200000},"thinkingLevel":"medium","isStreaming":false}}"#)
        case "prompt":
            if let refused = script["refuses_prompt"] as? String {
                say(#"{"id":"\#(id)","type":"response","command":"prompt","success":false,"error":"\#(refused)"}"#)
                return
            }
            let disposition = script["disposition"] as? String ?? "started"
            say(#"{"id":"\#(id)","type":"response","command":"prompt","success":true,"data":{"disposition":"\#(disposition)"}}"#)
            play("on_prompt", id: id)
        case "abort":
            say(#"{"id":"\#(id)","type":"response","command":"abort","success":true}"#)
            play("on_abort", id: id)
        case "set_model":
            // The answer is the model it now runs, which is the one asked for.
            say(#"{"id":"\#(id)","type":"response","command":"set_model","success":true,"data":{"provider":"\#(command["provider"] as? String ?? "")","id":"\#(command["modelId"] as? String ?? "")","contextWindow":200000}}"#)
            play("on_model", id: id)
        case "set_thinking_level":
            say(#"{"id":"\#(id)","type":"response","command":"set_thinking_level","success":true}"#)
            if let clamped = script["clamps_to"] as? String { say(#"{"type":"thinking_level_changed","level":"\#(clamped)"}"#) }
        case "extension_ui_response":
            // The gate's dialog was answered or cancelled: the script goes on
            // (on_response), where it can block a call or settle the turn.
            play("on_response", id: id)
        default:
            say(#"{"id":"\#(id)","type":"response","command":"\#(type)","success":true}"#)
        }
    }

    func run() {
        while let line = readLine(strippingNewline: true) {
            log.write(Data((line + "\n").utf8))
            if let command = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any] { handle(command) }
        }
    }
}

let arguments = CommandLine.arguments
// Asked before anything is launched, and with no script to play
// (HarnessLaunch.pi).
if arguments.contains("--version") {
    FileHandle.standardOutput.write(Data("1.4.0\n".utf8))
    exit(0)
}
guard arguments.count >= 3 else {
    FileHandle.standardError.write(Data("fake-pi: … <script> <log>\n".utf8))
    exit(2)
}
func argument(_ flag: String) -> String? {
    guard let at = arguments.firstIndex(of: flag) else { return nil }
    let next = arguments.index(after: at)
    return next < arguments.endIndex ? arguments[next] : nil
}
do {
    let fake = try FakePi(script: arguments[arguments.count - 2], log: arguments[arguments.count - 1],
                          session: argument("--session-id") ?? "fake-session")
    fake.run()
} catch {
    FileHandle.standardError.write(Data("fake-pi: \(error)\n".utf8))
    exit(1)
}
