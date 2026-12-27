import Foundation
import Synchronization

/// Bytes as they come, given back as whole lines: what is left of a line
/// waits for the rest. With a limit, a line longer than it is never kept
/// whole: what came of it is dropped as it comes, the rest of it up to its
/// newline is discarded, and it is given back as `.tooLong`, with its size
/// and its last few bytes (where a JSON-RPC message may name its id). Each
/// byte is looked at once, however many pieces a line comes in: a line of
/// hundreds of megabytes (a long thread's whole history, in one answer of
/// Codex's) takes time by its length, not by its square.
final class LineSplitter: Sendable {
    enum Piece: Equatable, Sendable {
        case line(String)
        /// A line over the limit, dropped: how long it was, and its end.
        case tooLong(bytes: Int, tail: String)
    }

    /// How much of an over-long line's end is kept.
    static let tailBytes = 256

    /// The longest line given back whole, in bytes (not counting its
    /// newline); nil for no limit.
    let limit: Int?

    private struct State {
        var buffer: [UInt8] = []
        /// How much of the buffer's start is known to have no newline.
        var searched = 0
        /// While a line over the limit is being discarded: how much of it
        /// has come so far, and its last bytes.
        var discarding: (bytes: Int, tail: [UInt8])?
    }

    private let state = Mutex(State())

    init(limit: Int? = nil) {
        self.limit = limit
    }

    /// The whole lines alone (for a splitter with no limit, every line).
    func add(_ data: Data) -> [String] {
        pieces(data).compactMap { if case .line(let line) = $0 { line } else { nil } }
    }

    /// The lines, and the over-long lines dropped, in order.
    func pieces(_ data: Data) -> [Piece] {
        let limit = self.limit
        return state.withLock { state in
            data.withUnsafeBytes { state.buffer.append(contentsOf: $0) }
            var pieces: [Piece] = []
            // Where the line being looked at begins: the ones before it go
            // from the buffer together, at the end.
            var start = 0
            while let end = Self.newline(in: state.buffer, from: max(start, state.searched)) {
                let line = state.buffer[start..<end]
                if let discarding = state.discarding {
                    state.discarding = nil
                    pieces.append(.tooLong(bytes: discarding.bytes + line.count, tail: Self.words(Self.tail(discarding.tail + line.suffix(Self.tailBytes)))))
                } else if let limit, line.count > limit {
                    pieces.append(.tooLong(bytes: line.count, tail: Self.words(Self.tail(line))))
                } else {
                    pieces.append(.line(Self.words(line)))
                }
                start = end + 1
            }
            // What is left has no newline yet: past the limit, it is dropped
            // as it comes.
            let rest = state.buffer[start...]
            if let discarding = state.discarding {
                state.discarding = (discarding.bytes + rest.count, Self.tail(discarding.tail + rest.suffix(Self.tailBytes)))
                state.buffer = []
            } else if let limit, rest.count > limit {
                state.discarding = (rest.count, Self.tail(rest))
                state.buffer = []
            } else if start > 0 {
                // A copy, so that a long line's memory goes with it.
                state.buffer = Array(rest)
            }
            state.searched = state.buffer.count
            return pieces
        }
    }

    /// The first newline at or after `from`.
    private static func newline(in buffer: [UInt8], from: Int) -> Int? {
        buffer.withUnsafeBytes { bytes in
            guard from < bytes.count, let base = bytes.baseAddress,
                  let found = memchr(base + from, 0x0A, bytes.count - from) else { return nil }
            return UnsafeRawPointer(found) - base
        }
    }

    private static func words(_ bytes: some Collection<UInt8>) -> String {
        String(decoding: bytes, as: UTF8.self)
    }

    private static func tail(_ bytes: some Collection<UInt8>) -> [UInt8] {
        Array(bytes.suffix(tailBytes))
    }
}
