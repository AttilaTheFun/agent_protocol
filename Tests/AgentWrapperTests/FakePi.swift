import Foundation
@testable import AgentWrapper

/// A stand-in for `pi --mode rpc`: the FakePi executable (Tests/FakePi), built
/// with the tests, which plays a scripted rpc exchange as Visor's fake-claude
/// plays Claude Code's. Run with pi's own arguments, then the script's path and
/// a log's: every line it is sent is kept in the log, for a test to read. Its
/// main.swift says what a script holds.
enum FakePi {
    /// The executable's path: beside the tests' bundle, where SwiftPM builds it
    /// (macOS), or beside the test runner (Linux).
    static let path: String = {
        let places = [Bundle(for: Marker.self).bundleURL.deletingLastPathComponent(),
                      URL(fileURLWithPath: (try? FileManager.default.destinationOfSymbolicLink(atPath: "/proc/self/exe"))
                          ?? CommandLine.arguments[0]).deletingLastPathComponent()]
        for place in places {
            let candidate = place.appendingPathComponent("FakePi").path
            if FileManager.default.isExecutableFile(atPath: candidate) { return candidate }
        }
        return places[0].appendingPathComponent("FakePi").path
    }()

    private final class Marker {}

    /// A script as a temporary file: its path. Each line is JSON.
    static func script(disposition: String? = nil, clampsTo: String? = nil, refusesPrompt: String? = nil,
                       onPrompt: [String] = [], onAbort: [String] = [], onResponse: [String] = [],
                       onGetState: [String]? = nil) throws -> String {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("pi-script-\(UUID().uuidString.prefix(8)).json")
        func parsed(_ json: String) throws -> Any { try JSONSerialization.jsonObject(with: Data(json.utf8)) }
        var object: [String: Any] = ["on_prompt": try onPrompt.map(parsed), "on_abort": try onAbort.map(parsed),
                                     "on_response": try onResponse.map(parsed)]
        if let disposition { object["disposition"] = disposition }
        if let clampsTo { object["clamps_to"] = clampsTo }
        if let refusesPrompt { object["refuses_prompt"] = refusesPrompt }
        if let onGetState { object["on_get_state"] = try onGetState.map(parsed) }
        try JSONSerialization.data(withJSONObject: object).write(to: file)
        return file.path
    }

    /// An exchange with a FakePi playing `script`: the lines the wrapper wrote,
    /// the events it heard, and what the fake was sent. Every line written is
    /// written first and the fake's stdin closed after, so the exchange is one
    /// way: the events of a whole scripted turn, in order.
    struct Exchange {
        let events: [PiClient.Event]
        /// What the wrapper wrote back besides the lines given (a dialog's
        /// answer).
        let said: [String]
        /// What the fake was sent, a JSON object a line.
        let sent: [[String: Any]]
    }

    /// Plays `script` against a PiClient given `lines`, and returns what came of
    /// it.
    static func play(_ script: String, settings: PiClient.Settings = .init(model: "", effort: ""),
                     lines: (inout PiClient) -> [String]) throws -> Exchange {
        let log = FileManager.default.temporaryDirectory.appendingPathComponent("fake-pi-\(UUID().uuidString.prefix(8)).log")
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = ["--mode", "rpc", "--session-id", "scripted", script, log.path]
        let input = Pipe()
        let output = Pipe()
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        var client = PiClient(settings: settings)
        let written = lines(&client)
        try process.run()
        input.fileHandleForWriting.write(Data((written.joined(separator: "\n") + "\n").utf8))
        try input.fileHandleForWriting.close()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        var events: [PiClient.Event] = []
        var said: [String] = []
        for line in String(decoding: data, as: UTF8.self).split(separator: "\n") {
            let (heard, answers) = client.take(String(line))
            events += heard
            said += answers
        }
        let logged = (try? String(contentsOf: log, encoding: .utf8)) ?? ""
        let sent = logged.split(separator: "\n").compactMap {
            (try? JSONSerialization.jsonObject(with: Data($0.utf8))) as? [String: Any]
        }
        return Exchange(events: events, said: said, sent: sent)
    }
}
