// A message sent while a turn runs, for every harness: it waits in the
// wrapper, never taken into the turn, and has a row of its own id only once
// it is begun. A driver tells by that row what an ended agent never began,
// to give it to the next one, and never one it may have acted on.

import AgentProtocol
@testable import AgentWrapper
import XCTest

enum WaitingMessage {
    /// The first turn runs on; "second" is sent, then the agent ends (or,
    /// `interrupted`, the turn is stopped and "second" begins).
    static func check(_ core: AgentCore, interrupted: Bool, file: StaticString = #filePath, line: UInt = #line) async throws {
        await core.send(id: "m1", text: "slow first")
        // Under way in the harness, not only in the wrapper.
        try await CodexHarnessTests.until { await core.state.busy }
        try await Task.sleep(for: .milliseconds(300))
        let waits = await core.send(id: "m2", text: "second")
        XCTAssertTrue(waits, "it waits for the turn", file: file, line: line)
        var users = await core.entries.filter { $0.role == .user }.map(\.id)
        XCTAssertEqual(users, ["m1"], "begun: the first alone, by its own id", file: file, line: line)
        let queued = await core.state.queued
        XCTAssertEqual(queued, ["second"], "and said to wait", file: file, line: line)
        if interrupted {
            await core.interrupt()
            try await CodexHarnessTests.until { await core.entries.contains { $0.id == "m2" } }
        }
        await core.stop(grace: .milliseconds(200))
        _ = await core.ended()
        // As a driver that dials in again is told: every row, with the end.
        let told = await core.attach()
        XCTAssertNotNil(told.ended, file: file, line: line)
        users = told.rows.filter { $0.role == .user }.map(\.id)
        XCTAssertEqual(users, interrupted ? ["m1", "m2"] : ["m1"], file: file, line: line)
        XCTAssertEqual(told.state.queued, interrupted ? [] : ["second"], file: file, line: line)
    }
}

extension AgentCoreTests {
    func testAMessageWaitingHasNoRowUntilBegun() async throws {
        for interrupted in [false, true] {
            let core = AgentCore(agent: .with { $0.uuid = "waits" }, spec: .with { $0.harness = "claude" },
                                 launch: HarnessLaunch(executable: FakeClaude.interruptible, arguments: []))
            try await core.start()
            try await WaitingMessage.check(core, interrupted: interrupted)
        }
    }
}

extension CodexHarnessTests {
    func testAMessageWaitingHasNoRowUntilBegun() async throws {
        for interrupted in [false, true] {
            try await WaitingMessage.check(run([[#"{"hang":true}"#]]).core, interrupted: interrupted)
        }
    }
}

extension ACPHarnessTests {
    func testAMessageWaitingHasNoRowUntilBegun() async throws {
        for interrupted in [false, true] {
            try await WaitingMessage.check(run([[#"{"hang":true}"#]]).core, interrupted: interrupted)
        }
    }
}
