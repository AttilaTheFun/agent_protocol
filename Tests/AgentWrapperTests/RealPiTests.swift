// The real pi, not the stand-in: model turns through AgentCore, and the raw
// protocol pi writes for one. Every other test in this suite plays FakePi, which
// was written from pi's docs; these are what those docs are checked against, so
// they say which line pi really emits and what PiLine and PiClient make of it.
//
// Off unless REAL_PI=1: they run the box's own `pi`, spend model turns, and
// need this Mac's pi configuration (~/.pi/agent) for their auth, none of which
// CI has. `REAL_PI=1 swift test --filter RealPiTests`. What they saw is left in
// /tmp/real-pi for the report: raw.jsonl (pi's stdout, a line), parsed.txt (each
// line and what the wrapper made of it), core-run.txt, core.log, pi-stderr.log.

import AgentProtocol
@testable import AgentWrapper
import Foundation
import Synchronization
import XCTest

final class RealPiTests: XCTestCase {
    /// The pi this box installed: the version the wrapper is written against
    /// (`HarnessLaunch.piSettlesTurn`).
    static let pi = "/opt/homebrew/bin/pi"

    /// Where the raw protocol, the log and the run's reading are kept, for the
    /// report.
    static let recorded = "/tmp/real-pi"

    /// A model turn takes as long as the provider does: this is the ceiling,
    /// and a turn still going at it is a failure the run says.
    static let deadline: Double = 120

    /// The turn both tests ask for: short, and the model's own words, so a row
    /// of them is not the message sent.
    static let saidReady = "Reply with the single word: ready"

    /// These are real turns: they run only where a person asked for one.
    static func onTheRealPi() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["REAL_PI"] == "1",
                          "REAL_PI=1 runs the real pi: it spends a model turn and needs this Mac's ~/.pi/agent")
        try XCTSkipUnless(FileManager.default.isExecutableFile(atPath: pi), "\(pi) isn't there")
        try FileManager.default.createDirectory(atPath: recorded, withIntermediateDirectories: true)
    }

    /// The spec a job under pi would carry: the harness, what to say (nothing,
    /// when the turn is sent later), and the folder it says it in. The model is
    /// pi's own (`~/.pi/agent`), which is the launch's business and not the
    /// spec's.
    static func spec(prompt: String, in folder: String, skipPermissions: Bool) -> AgentProtocol_V1_AgentSpec {
        var spec = AgentProtocol_V1_AgentSpec()
        spec.harness = "pi"
        spec.prompt = prompt
        spec.workingDirectory = folder
        // pi asks before it acts unless permissions are skipped, and the
        // wrapper says nothing of it either way: a run's notices are what pi
        // itself says.
        spec.skipPermissions = skipPermissions
        return spec
    }

    /// A folder of the run's own, under `recorded`, made.
    static func makeFolder(_ name: String) throws -> String {
        let folder = recorded + "/" + name
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        return folder
    }

    /// The launched pi, held by the watchdog's task too: a `Process` isn't
    /// `Sendable`, and one task reads its stdout while another may end it
    /// (`terminate` is a signal, not the object's state).
    final class Launched: @unchecked Sendable {
        let process: Process

        init(_ process: Process) { self.process = process }
    }

    /// What `attach`'s changes told, folded in the order they came: the rows by
    /// id, the state last said, and what went wrong.
    struct Heard: Sendable {
        var rows: [AgentProtocol_V1_TranscriptEntry] = []
        var state = AgentProtocol_V1_EphemeralState()
        var failures: [String] = []
        var notices: [String] = []
        var states: [String] = []
        var ended: String?
        var session = ""
        var wasBusy = false
        var idleAgain = false

        mutating func take(_ output: WrapperOutput) {
            switch output {
            case .entry(let row):
                if let at = rows.firstIndex(where: { $0.id == row.id }) {
                    rows[at] = row
                } else {
                    rows.append(row)
                }
            case .state(let state):
                self.state = state
                // A state as it arrived, each told once: the report's record of
                // what a driver would have seen.
                let now = Said.said(state)
                if states.last != now { states.append(now) }
                if state.busy { wasBusy = true }
                if wasBusy, !state.busy { idleAgain = true }
            case .failure(let why):
                failures.append(why)
            case .notice(let words):
                notices.append(words)
            case .ended(let why):
                ended = why
            case .sessionID(let id):
                session = id
            case .sideAnswer:
                break
            }
        }

        /// Nothing more waits: the turn ended, or it ended badly.
        var settled: Bool { idleAgain || !failures.isEmpty || ended != nil }

        /// The words the model's rows carry, joined.
        var said: String { rows.filter { $0.role != .user }.map(\.text).joined(separator: " ") }

        /// The reading of the run, kept in `recorded` for a person reading the
        /// test's outcome without its log: what a driver would have seen.
        func report(_ title: String, waited: Double, after: AgentProtocol_V1_EphemeralState, entries: Int) -> String {
            var lines: [String] = []
            lines.append("== " + title + " ==")
            lines.append("states: " + states.joined(separator: ", "))
            lines.append("session: " + session)
            lines.append("notices: " + (notices.isEmpty ? "none" : notices.joined(separator: " | ")))
            lines.append("failures: " + (failures.isEmpty ? "none" : failures.joined(separator: " | ")))
            lines.append("ended: " + (ended ?? "no"))
            lines.append("waited: " + String(format: "%.1f", waited) + "s")
            let spent = "spent input \(after.spent.input) cached \(after.spent.cached) output \(after.spent.output) cost \(after.spent.cost)"
            let tokens = "context \(after.contextUsed)/\(after.contextLimit)"
            lines.append("state after: " + Said.said(after) + ", model " + after.model + ", " + tokens + ", " + spent)
            lines.append("entries: " + String(entries))
            lines.append("rows:")
            for row in rows {
                let who = row.role == .user ? "user" : "agent"
                let words = row.text.isEmpty ? row.activities.joined(separator: " / ") : row.text
                let id = row.id.isEmpty ? "(no id)" : row.id
                lines.append("  " + who + " " + id + ": " + words)
            }
            return lines.joined(separator: "\n") + "\n"
        }
    }

    /// A turn under the real pi, watched from before the start. `sent` is a
    /// message sent once pi has said which session it is in, for the shape a
    /// driver uses; nil for the shape where the spec's own prompt is the turn's.
    struct Outcome: Sendable {
        /// The fold as it is once the stream has finished: its `ended` is the
        /// stop's own doing, so what the turn did is `beforeStop`'s.
        var run: Heard
        /// The same, read before the harness was ended.
        var beforeStop: Heard
        var after: AgentProtocol_V1_EphemeralState
        var entries: [AgentProtocol_V1_TranscriptEntry]
        var session: String
        var log: [String]
        var waited: Double
    }

    func turn(prompt: String, sent: String?, name: String, skipPermissions: Bool = true) async throws -> Outcome {
        let folder = try Self.makeFolder(name + "-" + UUID().uuidString.prefix(8).lowercased())
        let spec = Self.spec(prompt: prompt, in: folder, skipPermissions: skipPermissions)
        let launch = try HarnessLaunch.for(spec, piProgram: Self.pi)
        XCTAssertEqual(launch.executable, Self.pi, "the box's pi is the program")
        XCTAssertEqual(Array(launch.arguments.prefix(2)), ["--mode", "rpc"], "pi is asked for its rpc mode")
        XCTAssertNotNil(launch.pi, "the launch drives pi's rpc client")

        var agent = AgentProtocol_V1_AgentID()
        agent.uuid = "real-pi"
        agent.dispatcherURL = "http://dispatcher.nowhere"
        // What the wrapper logs of the run: pi's stderr (its diagnostics) and
        // the core's own words, kept for the report.
        let log = Mutex<[String]>([])
        let core = AgentCore(agent: agent, spec: spec, launch: launch) { line in
            log.withLock { $0.append(line) }
        }

        // Attached before the start, as a driver's first look is: nothing the
        // turn says can fall before the stream.
        let (rows, state, session, ended, changes) = await core.attach()
        XCTAssertEqual(rows.count, 0, "a fresh agent has said nothing yet")
        XCTAssertEqual(state.busy, false)
        XCTAssertNil(ended)
        XCTAssertTrue(session.isEmpty, "pi says its session with get_state, not before")
        let heard = Mutex(Heard())
        let watching = Task {
            for await output in changes { heard.withLock { $0.take(output) } }
        }
        let began = Date()
        try await core.start()
        if let sent {
            // The driver's shape: the turn is a message sent once the session is
            // known, not a prompt the spec carried.
            while Date().timeIntervalSince(began) < Self.deadline, heard.withLock({ $0.session.isEmpty }) {
                try? await Task.sleep(for: .milliseconds(50))
            }
            await core.send(id: "sent-1", text: sent)
        }
        while Date().timeIntervalSince(began) < Self.deadline, !heard.withLock({ $0.settled }) {
            try? await Task.sleep(for: .milliseconds(50))
        }
        let waited = Date().timeIntervalSince(began)
        let beforeStop = heard.withLock { $0 }
        // Ending the harness finishes the stream: the fold has every change by
        // the time it returns.
        await core.stop(grace: .seconds(2))
        await watching.value
        let outcome = Outcome(run: heard.withLock { $0 }, beforeStop: beforeStop, after: await core.state,
                              entries: await core.entries, session: await core.sessionID, log: log.withLock { $0 },
                              waited: waited)
        record(outcome.beforeStop.report(name, waited: waited, after: outcome.after, entries: outcome.entries.count),
               as: name + ".txt")
        record(outcome.log.joined(separator: "\n") + "\n", as: name + ".log")
        return outcome
    }

    /// Writes what the run said where the report can read it, before any
    /// assertion: a failed turn leaves its evidence too.
    func record(_ text: String, as name: String) {
        try? Data(text.utf8).write(to: URL(fileURLWithPath: Self.recorded + "/" + name))
    }

    /// The shape a job's own prompt makes: `start` sends it, and its turn runs
    /// under the box's own pi — its words a row, its settle the end of the turn.
    func testATurnFromTheSpecsPrompt() async throws {
        try Self.onTheRealPi()
        let run = try await turn(prompt: Self.saidReady, sent: nil, name: "core-run")
        XCTAssertTrue(run.beforeStop.failures.isEmpty, "no failure from pi: \(run.beforeStop.failures)")
        XCTAssertNil(run.beforeStop.ended, "the harness was still up when the turn ended")
        XCTAssertTrue(run.beforeStop.wasBusy, "the prompt began a run: \(run.beforeStop.states)")
        XCTAssertTrue(run.beforeStop.idleAgain, "agent_settled is the turn's end: \(run.beforeStop.states)")
        XCTAssertLessThan(run.waited, Self.deadline, "the turn ended inside the deadline: \(run.beforeStop.states)")
        XCTAssertFalse(run.after.busy, "the agent is free for the next message")
        // The model's words: a row of pi's own, not the user's message back.
        XCTAssertFalse(run.beforeStop.said.isEmpty, "a text row came: \(Self.words(run.beforeStop.rows))")
        XCTAssertTrue(run.beforeStop.said.lowercased().contains("ready"), "the words are the model's: \"\(run.beforeStop.said)\"")
        XCTAssertEqual(run.session, run.beforeStop.session, "the session the core holds is the one attach told")
        XCTAssertNotNil(UUID(uuidString: run.session), "the session is the id the launch named, which get_state said")
        // `get_state`'s model and window, and the message's usage: told as they
        // came, not zero.
        XCTAssertFalse(run.after.model.isEmpty, "the model get_state named: \(run.after.model)")
        XCTAssertGreaterThan(run.after.contextLimit, 0, "the window get_state named")
        XCTAssertGreaterThan(run.after.contextUsed, 0, "the tokens the assistant message carried")
        XCTAssertGreaterThan(run.after.spent.input, 0, "what the request spent")
    }

    /// Lines from a pipe, as they arrive: `FileHandle.bytes` is Darwin's, and
    /// this test also builds where the package does (Linux, swift-corelibs).
    static func lines(of handle: FileHandle) -> AsyncStream<String> {
        AsyncStream { continuation in
            Task {
                var buffer = Data()
                while true {
                    guard let chunk = try? handle.read(upToCount: 4096), !chunk.isEmpty else { break }
                    buffer.append(chunk)
                    while let break_ = buffer.firstIndex(of: UInt8(ascii: "\n")) {
                        let piece = buffer[buffer.startIndex..<break_]
                        buffer.removeSubrange(buffer.startIndex...break_)
                        continuation.yield(String(decoding: piece, as: UTF8.self))
                    }
                }
                if !buffer.isEmpty { continuation.yield(String(decoding: buffer, as: UTF8.self)) }
                continuation.finish()
            }
        }
    }

    /// The shape a driver makes: no prompt in the spec, the turn a message sent
    /// after attach (`core.send(id:text:)`), once pi has said its session.
    func testATurnSentAfterAttach() async throws {
        try Self.onTheRealPi()
        // Not skipping permissions: the gate is on in the launch's environment,
        // and still nothing is said of it — the approval request is the telling.
        let run = try await turn(prompt: "", sent: Self.saidReady, name: "sent-run", skipPermissions: false)
        XCTAssertEqual(run.beforeStop.rows.filter { $0.role == .user }.map(\.text).first, Self.saidReady,
                       "the row is the message sent")
        XCTAssertTrue(run.beforeStop.failures.isEmpty, "no failure from pi: \(run.beforeStop.failures)")
        XCTAssertNil(run.beforeStop.ended, "the harness was still up when the turn ended")
        XCTAssertTrue(run.beforeStop.idleAgain, "agent_settled is the turn's end: \(run.beforeStop.states)")
        XCTAssertFalse(run.after.busy, "the agent is free for the next message")
        XCTAssertTrue(run.beforeStop.said.lowercased().contains("ready"), "the words are the model's: \"\(run.beforeStop.said)\"")
        XCTAssertFalse(run.beforeStop.notices.contains { $0.contains("approval request") },
                       "no gate notice with the first turn: \(run.beforeStop.notices)")
    }

    /// The protocol as pi really writes it: the launch `HarnessLaunch.for`
    /// builds, the commands `PiClient` writes, and every line pi says, kept as
    /// it came. The core keeps no copy of pi's stdout (AgentCore.start hands
    /// each line to PiClient and nothing else), so the record is made here,
    /// through the same launcher and the same client.
    ///
    /// Each line is also read the way the wrapper reads it (`PiLine.read`, then
    /// `PiClient.take`), and that reading is kept beside it: a line pi says and
    /// nothing comes of is the mismatch this test is for.
    func testTheRawProtocolTheRealPiWrites() async throws {
        try Self.onTheRealPi()
        let folder = try Self.makeFolder("raw-" + UUID().uuidString.prefix(8).lowercased())
        // No prompt in the spec: the turn is asked for here, once `get_state`
        // has answered, as a driver asks it.
        let spec = Self.spec(prompt: "", in: folder, skipPermissions: true)
        let launch = try HarnessLaunch.for(spec, piProgram: Self.pi)
        let raw = Self.recorded + "/raw.jsonl"
        _ = FileManager.default.createFile(atPath: raw, contents: nil)
        let lines = try FileHandle(forWritingTo: URL(fileURLWithPath: raw))
        var reading: [String] = []

        let process = Process()
        process.executableURL = URL(fileURLWithPath: launch.executable)
        process.arguments = launch.arguments
        process.environment = HarnessLaunch.environment(from: ProcessInfo.processInfo.environment)
            .merging(launch.environment) { $1 }
        process.currentDirectoryURL = URL(fileURLWithPath: folder, isDirectory: true)
        let input = Pipe(), output = Pipe(), errors = Pipe()
        process.standardInput = input
        process.standardOutput = output
        process.standardError = errors
        try process.run()
        // A pi that never settles is ended at the deadline, so the read below
        // can't wait on it for ever.
        let running = Launched(process)
        let watchdog = Task { @Sendable in
            try? await Task.sleep(for: .seconds(Self.deadline))
            running.process.terminate()
        }
        defer {
            watchdog.cancel()
            if process.isRunning { process.terminate() }
            try? lines.close()
        }

        var client = PiClient(settings: .init(model: "", effort: ""))
        func write(_ out: [String]) {
            for line in out { try? input.fileHandleForWriting.write(contentsOf: Data((line + "\n").utf8)) }
        }
        write(client.open())

        var asked = false
        var settled = false
        var text = false
        let began = Date()
        for await line in Self.lines(of: output.fileHandleForReading) {
            lines.write(Data((line + "\n").utf8))
            let read = PiLine.read(line)
            let (events, back) = client.take(line)
            write(back)
            reading.append("\(String(line.prefix(200)))\n  PiLine: \(read)\n  PiClient: \(events)")
            // The turn is asked for once pi has said which session it is in,
            // which is what a driver waits for (`get_state`'s answer).
            if !asked, events.contains(where: Self.isSession) {
                asked = true
                write(client.prompt(Self.saidReady))
            }
            if events.contains(where: Self.isText) { text = true }
            if events.contains(where: Self.isSettled) { settled = true; break }
            if Date().timeIntervalSince(began) > Self.deadline { break }
        }
        // pi ends when its stdin closes (rpc.md §Shutdown): asked, not waited on.
        try? input.fileHandleForWriting.close()
        process.waitUntilExit()
        try? lines.close()
        record(reading.joined(separator: "\n") + "\n", as: "parsed.txt")
        // The diagnostics pi wrote, for the report: its stderr is no protocol,
        // and this is where it says why a run refused to start.
        record((try? errors.fileHandleForReading.readToEnd()).map { String(decoding: $0, as: UTF8.self) } ?? "",
               as: "pi-stderr.log")

        XCTAssertTrue(asked, "get_state answered: \(reading.prefix(4))")
        XCTAssertTrue(text, "the run's words came as a text delta: \(reading)")
        XCTAssertTrue(settled, "a turn asked for on the real pi settles: \(reading.suffix(6))")
        let saidRaw = (try? String(contentsOfFile: raw, encoding: .utf8)) ?? ""
        XCTAssertTrue(saidRaw.contains("agent_settled"), "the raw record holds the event the wrapper ends a turn on")
        XCTAssertTrue(saidRaw.contains("\"disposition\":\"started\""), "the prompt's answer is the shape PiLine reads")
    }

    static func isSession(_ event: PiClient.Event) -> Bool {
        if case .session = event { return true }
        return false
    }

    static func isText(_ event: PiClient.Event) -> Bool {
        if case .text = event { return true }
        return false
    }

    static func isSettled(_ event: PiClient.Event) -> Bool {
        if case .settled = event { return true }
        return false
    }

    static func words(_ rows: [AgentProtocol_V1_TranscriptEntry]) -> [String] {
        rows.map { "\($0.role == .user ? "user" : "agent"): \($0.text.isEmpty ? $0.activities.joined() : $0.text)" }
    }
}
