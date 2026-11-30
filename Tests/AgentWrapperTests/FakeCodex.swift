import Foundation

/// A stand-in for `codex app-server`: JSON-RPC a line on stdio, played from
/// a recording, as Visor's fake-claude plays Claude Code's. Written to a
/// temporary file as a Python script, run with codex's arguments, then the
/// recording's path and a log's: every line it is sent is kept in the log, for a test to read.
///
/// The recording is a JSON object:
/// - `thread`: the result `thread/start` and `thread/resume` answer with
///   (its `thread.id` is the thread's, unless resumed);
/// - `turns`: for each `turn/start` in order (the last again after them),
///   the lines it plays, `$THREAD` and `$TURN` replaced. A line that is a
///   request of the server's (an `id` and a `method`) waits for the
///   wrapper's answer before the next. `{"hang": true}` leaves the turn
///   under way until it is interrupted: `turn/interrupt` ends it,
///   `turn/completed` with status "interrupted".
///
/// `turn/start` is answered at once with its turn (`turn-<n>`);
/// `thread/compact/start` with `{}`, then `thread/compacted`; anything else
/// with `{}`.
enum FakeCodex {
    static let script = #"""
    import json, sys
    # After codex's own arguments (app-server, -c …): the recording, the log.
    recording = json.load(open(sys.argv[-2]))
    log = open(sys.argv[-1], "a")
    thread = recording["thread"]["thread"]["id"]
    turns = recording.get("turns", [])
    started = 0
    hanging = None

    def say(text):
        print(text, flush=True)

    def incoming():
        for line in sys.stdin:
            log.write(line)
            log.flush()
            yield json.loads(line)

    messages = incoming()

    def answer(id, result):
        say(json.dumps({"id": id, "result": result}))

    def play(turn, lines):
        global hanging
        for line in lines:
            if line.get("hang"):
                hanging = turn
                return
            text = json.dumps(line).replace("$THREAD", thread).replace("$TURN", turn)
            say(text)
            if "id" in line and "method" in line:
                # A request of the server's: the wrapper's answer first.
                for message in messages:
                    if "method" not in message and message.get("id") == line["id"]:
                        break
                    handle(message)

    def handle(message):
        global thread, started, hanging
        method = message.get("method")
        if method is None or "id" not in message:
            return
        id = message["id"]
        if method == "initialize":
            answer(id, {"userAgent": "fake-codex/0.169.0", "platformFamily": "unix", "platformOs": "linux"})
        elif method in ("thread/start", "thread/resume"):
            if method == "thread/resume":
                thread = message["params"]["threadId"]
            result = dict(recording["thread"])
            result["thread"] = dict(result["thread"], id=thread)
            answer(id, result)
        elif method == "turn/start":
            started += 1
            turn = "turn-%d" % started
            answer(id, {"turn": {"id": turn, "items": [], "status": "inProgress", "error": None}})
            if turns:
                play(turn, turns[min(started, len(turns)) - 1])
        elif method == "turn/interrupt":
            answer(id, {})
            if hanging:
                turn, hanging = hanging, None
                say(json.dumps({"method": "turn/completed", "params": {"threadId": thread, "turn": {
                    "id": turn, "items": [], "status": "interrupted", "error": None}}}))
        elif method == "thread/compact/start":
            answer(id, {})
            say(json.dumps({"method": "thread/compacted", "params": {"threadId": thread, "turnId": "compact"}}))
        else:
            answer(id, {})

    for message in messages:
        handle(message)
    """#

    /// The script's path, made once.
    static let path = FakeClaude.write(script)

    /// A recording as a temporary file: its path. `thread` and each of the
    /// turns' lines are JSON.
    static func recording(thread: String = threadStarted, turns: [[String]]) throws -> String {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("codex-recording-\(UUID().uuidString.prefix(8)).json")
        func parsed(_ json: String) throws -> Any { try JSONSerialization.jsonObject(with: Data(json.utf8)) }
        let object: [String: Any] = ["thread": try parsed(thread), "turns": try turns.map { try $0.map(parsed) }]
        try JSONSerialization.data(withJSONObject: object).write(to: file)
        return file.path
    }

    /// thread/start's answer, as codex-cli 0.169.0 gave it (trimmed of
    /// what the wrapper doesn't read).
    static let threadStarted = #"{"thread":{"id":"01a22a57-ed69-7960-ab41-03c605280d5b","sessionId":"01a22a57-ed69-7960-ab41-03c605280d5b","preview":"","ephemeral":false,"parentThreadId":null},"model":"gpt-6.1-sol","modelProvider":"openai","approvalPolicy":"on-request","approvalsReviewer":"user","sandbox":{"type":"workspaceWrite","writableRoots":[],"networkAccess":false},"reasoningEffort":null,"multiAgentMode":"explicitRequestOnly"}"#
}
