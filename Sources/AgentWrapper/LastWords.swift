import Foundation
import Synchronization

/// The end of what a harness wrote to its standard error, for the reason
/// its end gives: a harness that can't start (not signed in, say) says why
/// there and nowhere else. One that answers with an error's code instead of
/// its protocol (Ori's `{"ok": false, "error": {"code": …}}`) has it said
/// too, which a driver can go by where the words may change.
final class LastWords: Sendable {
    /// How much is kept, and how much of it a reason says.
    static let keptBytes = 4096
    static let saidCharacters = 400

    private struct State {
        var kept = Data()
        /// All of its standard output, while it's no more than an error's.
        var answer: Data? = Data()
        var open = 2
    }

    private let state = Mutex(State())

    func add(_ data: Data) {
        state.withLock { $0.kept = Data(($0.kept + data).suffix(Self.keptBytes)) }
    }

    /// What it wrote to its standard output, let go of once it's more than
    /// an error would be: it speaks its protocol.
    func add(answer data: Data) {
        state.withLock {
            guard let had = $0.answer else { return }
            $0.answer = had.count + data.count > Self.keptBytes ? nil : had + data
        }
    }

    /// Nothing more comes of one of the two.
    func finish() { state.withLock { $0.open -= 1 } }

    /// How it failed, as its end says after its status: its error's code in
    /// brackets, then its last two lines with anything on them, as one,
    /// without a terminal's colours; nothing where it gave neither. Waits a little for the
    /// rest: the process's end may be known before its last words are read,
    /// and a child of its own may hold the pipe open after it.
    func said(within limit: Duration = .milliseconds(500)) async -> String {
        let until = ContinuousClock.now + limit
        while state.withLock({ $0.open > 0 }), ContinuousClock.now < until { try? await Task.sleep(for: .milliseconds(10)) }
        let (kept, answer) = state.withLock { ($0.kept, $0.answer) }
        return (Self.code(answer ?? Data()).map { " (\($0))" } ?? "")
            + (Self.reason(String(decoding: kept, as: UTF8.self)).map { ": " + $0 } ?? "")
    }

    /// The code in an error's JSON, when that is all there is.
    static func code(_ answer: Data) -> String? {
        guard let object = try? JSONSerialization.jsonObject(with: answer) as? [String: Any],
              let code = (object["error"] as? [String: Any])?["code"] as? String,
              code.count <= 100, code.wholeMatch(of: /[A-Za-z0-9_.\-]+/) != nil else { return nil }
        return code
    }

    static func reason(_ text: String) -> String? {
        let plain = text.replacing(/\u{1B}\[[0-9;?]*[A-Za-z]/, with: "")
        let lines = plain.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        let said = String(lines.suffix(2).joined(separator: " ").suffix(saidCharacters))
        return said.isEmpty ? nil : said
    }
}
