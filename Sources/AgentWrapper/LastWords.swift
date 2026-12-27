import Foundation
import Synchronization

/// The end of what a harness wrote to its standard error, for the reason
/// its end gives: a harness that can't start (not signed in, say) says why
/// there and nowhere else.
final class LastWords: Sendable {
    /// How much is kept, and how much of it a reason says.
    static let keptBytes = 4096
    static let saidCharacters = 400

    private let state = Mutex((kept: Data(), whole: false))

    func add(_ data: Data) {
        state.withLock { $0.kept = Data(($0.kept + data).suffix(Self.keptBytes)) }
    }

    /// Nothing more comes.
    func finish() { state.withLock { $0.whole = true } }

    /// Its last two lines with anything on them, as one, without a
    /// terminal's colours; nil when it wrote none. Waits a little for the
    /// rest: the process's end may be known before its last words are read,
    /// and a child of its own may hold the pipe open after it.
    func said(within limit: Duration = .milliseconds(500)) async -> String? {
        let until = ContinuousClock.now + limit
        while !state.withLock({ $0.whole }), ContinuousClock.now < until { try? await Task.sleep(for: .milliseconds(10)) }
        return Self.reason(String(decoding: state.withLock { $0.kept }, as: UTF8.self))
    }

    static func reason(_ text: String) -> String? {
        let plain = text.replacing(/\u{1B}\[[0-9;?]*[A-Za-z]/, with: "")
        let lines = plain.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        let said = String(lines.suffix(2).joined(separator: " ").suffix(saidCharacters))
        return said.isEmpty ? nil : said
    }
}
