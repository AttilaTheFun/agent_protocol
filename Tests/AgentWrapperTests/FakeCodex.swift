import Foundation

/// A stand-in for `codex app-server`: the FakeCodex executable
/// (Tests/FakeCodex), built with the tests, which plays a recording as
/// Visor's fake-claude plays Claude Code's. Run with codex's arguments, then
/// the recording's path and a log's: every line it is sent is kept in the
/// log, for a test to read. Its main.swift says what a recording holds.
enum FakeCodex {
    /// The executable's path: beside the tests' bundle, where SwiftPM
    /// builds it (macOS), or beside the test runner (Linux).
    static let path: String = {
        let places = [Bundle(for: Marker.self).bundleURL.deletingLastPathComponent(),
                      URL(fileURLWithPath: (try? FileManager.default.destinationOfSymbolicLink(atPath: "/proc/self/exe"))
                          ?? CommandLine.arguments[0]).deletingLastPathComponent()]
        for place in places {
            let candidate = place.appendingPathComponent("FakeCodex").path
            if FileManager.default.isExecutableFile(atPath: candidate) { return candidate }
        }
        return places[0].appendingPathComponent("FakeCodex").path
    }()

    private final class Marker {}

    /// A recording as a temporary file: its path. `thread` and each of the
    /// turns' lines are JSON.
    static func recording(thread: String = threadStarted, turns: [[String]], account: String? = nil, rateLimits: String? = nil,
                          side: [String]? = nil, refusals: Int = 0) throws -> String {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("codex-recording-\(UUID().uuidString.prefix(8)).json")
        func parsed(_ json: String) throws -> Any { try JSONSerialization.jsonObject(with: Data(json.utf8)) }
        var object: [String: Any] = ["thread": try parsed(thread), "turns": try turns.map { try $0.map(parsed) }]
        if let account { object["account"] = try parsed(account) }
        if let rateLimits { object["rateLimits"] = try parsed(rateLimits) }
        if let side { object["side"] = try side.map(parsed) }
        if refusals != 0 { object["refusals"] = refusals }
        try JSONSerialization.data(withJSONObject: object).write(to: file)
        return file.path
    }

    /// thread/start's answer, as codex-cli 0.169.0 gave it (trimmed of
    /// what the wrapper doesn't read).
    static let threadStarted = #"{"thread":{"id":"01a22a57-ed69-7960-ab41-03c605280d5b","sessionId":"01a22a57-ed69-7960-ab41-03c605280d5b","preview":"","ephemeral":false,"parentThreadId":null},"model":"gpt-6.1-sol","modelProvider":"openai","approvalPolicy":"on-request","approvalsReviewer":"user","sandbox":{"type":"workspaceWrite","writableRoots":[],"networkAccess":false},"reasoningEffort":null,"multiAgentMode":"explicitRequestOnly"}"#
}
