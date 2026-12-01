// What an agent's account and conversation have used, told in its state
// (EphemeralState.spent, plan, subscription, limits), as Visor's host path
// reads it: Claude's init (apiKeySource), rate_limit_event and each turn's
// result; Codex's account reads, its thread's token totals and its limits'
// updates, each laid over the ones before.

import AgentProtocol
import AgentWrapper
import XCTest

final class UsageTests: XCTestCase {
    /// A stand-in for Claude Code on a subscription: its init says
    /// `apiKeySource` "none"; each turn says a rate-limit event, then its
    /// result with the conversation's running total (the second's larger).
    static let script = #"""
    import json, sys
    def say(line):
        print(json.dumps(line), flush=True)
    turn = 0
    for line in sys.stdin:
        message = json.loads(line)
        if message.get("type") != "user":
            continue
        turn += 1
        say({"type": "system", "subtype": "init", "session_id": "usage-session", "model": "claude-opus-5-5", "apiKeySource": "none"})
        say({"type": "rate_limit_event", "rate_limit_info": {"status": "allowed", "unifiedWindows": {
            "seven_day_opus": {"utilization": 0.4, "resetsAt": 1796600000},
            "five_hour": {"utilization": 0.1 * turn, "resetsAt": 1796010000}}}})
        say({"type": "assistant", "message": {"id": "msg-%d" % turn, "content": [{"type": "text", "text": "turn %d" % turn}]}})
        say({"type": "result", "subtype": "success", "is_error": False, "result": "turn %d" % turn,
             "total_cost_usd": 0.25 * turn,
             "modelUsage": {"claude-opus-5-5": {"inputTokens": 100 * turn, "outputTokens": 20 * turn,
                                                 "cacheReadInputTokens": 1000 * turn, "cacheCreationInputTokens": 50}}})
    """#

    static let path = FakeClaude.write(script)

    func testClaudesPlanLimitsAndSpendingAreToldAsTheHostPathReadsThem() async throws {
        var spec = AgentProtocol_V1_AgentSpec()
        spec.harness = "claude"
        spec.workingDirectory = FileManager.default.temporaryDirectory.path
        var agent = AgentProtocol_V1_AgentID()
        agent.uuid = "usage"
        agent.dispatcherURL = "http://dispatcher"
        let core = AgentCore(agent: agent, spec: spec, launch: HarnessLaunch(executable: Self.path, arguments: []))
        try await core.start()

        await core.send(id: "m1", text: "one")
        try await idle(core, after: "turn 1")
        var state = await core.state
        XCTAssertEqual(state.plan, "Subscription")
        XCTAssertTrue(state.subscription)
        XCTAssertEqual(state.limits.map(\.name), ["5-hour", "Weekly (Opus)"], "the five-hour first")
        XCTAssertEqual(state.limits.first?.used ?? 0, 0.1, accuracy: 1e-9)
        XCTAssertEqual(state.limits.first?.resets, 1796010000)
        XCTAssertTrue(state.hasSpent)
        XCTAssertEqual(state.spent.input, 100 + 1000 + 50, "cache reads and writes counted as sent")
        XCTAssertEqual(state.spent.cached, 1000)
        XCTAssertEqual(state.spent.output, 20)
        XCTAssertEqual(state.spent.cost, 0.25)

        await core.send(id: "m2", text: "two")
        try await idle(core, after: "turn 2")
        state = await core.state
        XCTAssertEqual(state.spent.input, 200 + 2000 + 50, "the running total, grown")
        XCTAssertEqual(state.spent.cost, 0.5)
        XCTAssertEqual(state.limits.first?.used ?? 0, 0.2, accuracy: 1e-9)
        await core.stop(grace: .milliseconds(200))
    }

    /// Idle again, `text` a row.
    func idle(_ core: AgentCore, after text: String) async throws {
        for _ in 0..<250 {
            if await core.entries.contains(where: { $0.text == text }), !(await core.state.busy) { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTFail("no \(text)")
    }

    func testWindowNames() {
        XCTAssertEqual(AccountUsageNames.claude("five_hour"), "5-hour")
        XCTAssertEqual(AccountUsageNames.claude("seven_day"), "Weekly")
        XCTAssertEqual(AccountUsageNames.claude("seven_day_sonnet"), "Weekly (Sonnet)")
        XCTAssertEqual(AccountUsageNames.claude("overage_credits"), "Overage credits")
        XCTAssertEqual(AccountUsageNames.codex(300), "5-hour")
        XCTAssertEqual(AccountUsageNames.codex(10_080), "Weekly")
        XCTAssertEqual(AccountUsageNames.codex(nil), "Limit")
    }
}

extension CodexHarnessTests {
    func testCodexsPlanLimitsAndSpendingAreTold() async throws {
        let account = #"{"account":{"type":"chatgpt","email":"someone@example.com","planType":"pro"},"requiresOpenaiAuth":true}"#
        let limits = #"{"rateLimits":{"primary":{"usedPercent":25.0,"windowDurationMins":300,"resetsAt":1796010000},"secondary":{"usedPercent":10.0,"windowDurationMins":10080,"resetsAt":1796600000},"credits":{"hasCredits":true,"unlimited":false,"balance":"12.5"}}}"#
        let turn = [
            #"{"method":"turn/started","params":{"threadId":"$THREAD","turn":{"id":"$TURN","items":[],"status":"inProgress"}}}"#,
            #"{"method":"thread/tokenUsage/updated","params":{"threadId":"$THREAD","turnId":"$TURN","tokenUsage":{"total":{"totalTokens":5300,"inputTokens":5000,"cachedInputTokens":4000,"outputTokens":300,"reasoningOutputTokens":0},"last":{"totalTokens":5300},"modelContextWindow":272000}}}"#,
            #"{"method":"account/rateLimits/updated","params":{"rateLimits":{"primary":{"usedPercent":30.0,"windowDurationMins":300,"resetsAt":1796010000}}}}"#,
            #"{"method":"item/completed","params":{"threadId":"$THREAD","turnId":"$TURN","item":{"type":"agentMessage","id":"msg_1","text":"Done.","phase":"final_answer"}}}"#,
            #"{"method":"turn/completed","params":{"threadId":"$THREAD","turn":{"id":"$TURN","items":[],"status":"completed","error":null}}}"#,
        ]
        let run = try await run([turn], account: account, rateLimits: limits)
        // The account's reads answered (once the thread is there) before
        // the turn, whose update is laid over them.
        for _ in 0..<250 where await run.core.state.limits.isEmpty { try await Task.sleep(for: .milliseconds(20)) }
        let read = await run.core.state
        XCTAssertEqual(read.plan, "ChatGPT Pro", "told from account/read, before any turn")
        XCTAssertEqual(read.limits.first?.used ?? 0, 0.25, accuracy: 1e-9)
        await run.core.send(id: "m1", text: "hi")
        _ = await states(of: run)
        let state = await run.core.state
        XCTAssertEqual(state.plan, "ChatGPT Pro")
        XCTAssertTrue(state.subscription)
        XCTAssertEqual(state.limits.map(\.name), ["5-hour", "Weekly", "Credits"])
        XCTAssertEqual(state.limits.first?.used ?? 0, 0.30, accuracy: 1e-9, "the update laid over the read")
        XCTAssertEqual(state.limits[1].used, 0.10, "the weekly kept from the read: the update didn't say it")
        XCTAssertEqual(state.limits.last?.left, 12.5)
        XCTAssertEqual(state.limits.last?.unit, "credits")
        XCTAssertEqual(state.spent.input, 5000)
        XCTAssertEqual(state.spent.cached, 4000)
        XCTAssertEqual(state.spent.output, 300)
        XCTAssertFalse(state.spent.hasCost, "Codex prices nothing")
        await run.core.stop(grace: .milliseconds(200))
    }
}
