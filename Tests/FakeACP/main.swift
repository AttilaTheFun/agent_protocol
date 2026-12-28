// fake-acp: a stand-in for an agent of the Agent Client Protocol (`agy acp`)
// in the wrapper's tests, JSON-RPC a line on stdio, played from a recording
// as FakeCodex plays Codex's. After the agent's own arguments it takes the
// recording's path and a log's: every line it is sent is kept in the log.
//
// The recording is a JSON object:
// - `session`: the result `session/new`, `session/fork` and
//   `session/resume` answer with, or `sessionError`, the error they do;
// - `turns`: for each `session/prompt` in order (the last again after
//   them), the updates it plays (`params.update` of a `session/update`),
//   then its answer: `{"stop": "<stopReason>"}` or `{"error": {…}}`. A line
//   with a `method` is a request of the agent's, which waits for the
//   wrapper's answer. `{"hang": true}` leaves the turn under way until
//   `session/cancel`, which answers the prompt "cancelled".

import Foundation

struct FakeACP {
    let recording: [String: Any]
    let log: FileHandle
    var prompts = 0

    func next() -> [String: Any]? {
        while let line = readLine(strippingNewline: true) {
            log.write(Data((line + "\n").utf8))
            if let message = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any] { return message }
        }
        return nil
    }

    func say(_ object: [String: Any]) {
        var object = object
        object["jsonrpc"] = "2.0"
        let data = (try? JSONSerialization.data(withJSONObject: object, options: [.withoutEscapingSlashes, .sortedKeys])) ?? Data()
        FileHandle.standardOutput.write(data + Data("\n".utf8))
    }

    mutating func run() {
        while let message = next() {
            guard let id = message["id"], let method = message["method"] as? String else { continue }
            let params = message["params"] as? [String: Any] ?? [:]
            switch method {
            case "initialize":
                say(["id": id, "result": ["protocolVersion": 1, "agentCapabilities": ["loadSession": true]]])
            case "session/new", "session/resume", "session/fork":
                if let error = recording["sessionError"] { say(["id": id, "error": error]) } else {
                    say(["id": id, "result": recording["session"] ?? [String: Any]()])
                }
            case "session/prompt":
                play(id, session: params["sessionId"] as? String ?? "")
            default:
                say(["id": id, "result": [String: Any]()])
            }
        }
    }

    mutating func play(_ prompt: Any, session: String) {
        let turns = recording["turns"] as? [[[String: Any]]] ?? []
        guard !turns.isEmpty else { return say(["id": prompt, "result": ["stopReason": "end_turn"]]) }
        let turn = turns[min(prompts, turns.count - 1)]
        prompts += 1
        for line in turn {
            if let stop = line["stop"] { return say(["id": prompt, "result": ["stopReason": stop]]) }
            if let error = line["error"] { return say(["id": prompt, "error": error]) }
            if line["method"] != nil {
                say(line)
                while let answer = next(), answer["method"] != nil {}
                continue
            }
            if line["hang"] != nil {
                while let message = next(), message["method"] as? String != "session/cancel" {}
                return say(["id": prompt, "result": ["stopReason": "cancelled"]])
            }
            say(["method": "session/update", "params": ["sessionId": session, "update": line]])
        }
    }
}

let arguments = CommandLine.arguments
guard arguments.count > 2,
      let recording = (try? JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: arguments[arguments.count - 2])))) as? [String: Any]
else { exit(2) }
let logPath = arguments[arguments.count - 1]
_ = FileManager.default.createFile(atPath: logPath, contents: nil)
guard let log = FileHandle(forWritingAtPath: logPath) else { exit(2) }
var fake = FakeACP(recording: recording, log: log)
fake.run()
