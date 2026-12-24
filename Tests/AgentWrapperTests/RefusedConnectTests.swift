// A driver whose first connection is refused, as a wrapper with no token is
// refused: the notice a user was owed must survive it. 184b0cf fixed one way
// an owed notice could be spent (a look at the end); attach spent another.

import AgentProtocol
import AgentWrapper
import Foundation
import GRPCCore
import GRPCNIOTransportHTTP2
import Synchronization
import XCTest

/// A driver that refuses its first connection, as a wrapper with no token is
/// refused, and keeps what it hears once it lets one in.
final class RefusingDriver: AgentProtocol_V1_AgentDriver.SimpleServiceProtocol {
    let calls = Mutex<Int>(0)
    let heard = Mutex<[String]>([])

    func connect(request: RPCAsyncSequence<AgentProtocol_V1_WrapperMessage, any Error>,
                 response: RPCWriter<AgentProtocol_V1_DriverMessage>, context: ServerContext) async throws {
        let call = calls.withLock { $0 += 1; return $0 }
        if call == 1 { throw RPCError(code: .unauthenticated, message: "The call shows no token") }
        for try await message in request {
            if case .notice(let words) = message.message { heard.withLock { $0.append(words) } }
        }
    }

    func conversation(request: AgentProtocol_V1_ConversationRequest, response: RPCWriter<AgentProtocol_V1_ConversationFile>,
                      context: ServerContext) async throws {
        throw RPCError(code: .unimplemented, message: "no Conversation")
    }

    func returnConversation(request: RPCAsyncSequence<AgentProtocol_V1_ReturnedConversation, any Error>,
                            context: ServerContext) async throws -> AgentProtocol_V1_ReturnedConversationAck {
        throw RPCError(code: .unimplemented, message: "no ReturnConversation")
    }
}

final class RefusedConnectTests: XCTestCase {
    /// A notice owed before any driver attached: a job's own prompt that pi has
    /// no counterpart for, said where it began and kept for the first connect.
    func testARefusedFirstConnectDoesNotSpendTheOwedNotice() async throws {
        let driver = RefusingDriver()
        let transport = HTTP2ServerTransport.Posix(address: .ipv4(host: "127.0.0.1", port: 0), transportSecurity: .plaintext)
        var heard: [String] = []
        var calls = 0
        try await withGRPCServer(transport: transport, services: [driver]) { server in
            let address = try await transport.listeningAddress
            let port = try XCTUnwrap(address.ipv4?.port)
            let script = try FakePi.script(onPrompt: [#"{"type":"agent_start"}"#])
            let log = FileManager.default.temporaryDirectory
                .appendingPathComponent("fake-pi-refused-\(UUID().uuidString.prefix(8)).log")
            var spec = AgentProtocol_V1_AgentSpec()
            spec.harness = "pi"
            spec.prompt = "/goal ship it"
            spec.workingDirectory = FileManager.default.temporaryDirectory.path
            var agent = AgentProtocol_V1_AgentID()
            agent.uuid = "a-refused"
            agent.dispatcherURL = "http://dispatcher"
            var launch = try HarnessLaunch.for(spec, piProgram: FakePi.path)
            launch.arguments += [script, log.path]
            let core = AgentCore(agent: agent, spec: spec, launch: launch)
            try await core.start()
            let link = try XCTUnwrap(DriverLink(url: "http://127.0.0.1:\(port)", core: core, hostName: "probe"))
            let linking = Task { await link.run() }
            // The first connect is refused; the second is a second later.
            let deadline = Date().addingTimeInterval(12)
            while Date() < deadline, driver.calls.withLock({ $0 }) < 2 {
                try? await Task.sleep(for: .milliseconds(50))
            }
            try? await Task.sleep(for: .milliseconds(1500))
            heard = driver.heard.withLock { $0 }
            calls = driver.calls.withLock { $0 }
            await core.stop(grace: .milliseconds(200))
            linking.cancel()
            _ = await core.ended()
            server.beginGracefulShutdown()
        }
        XCTAssertEqual(calls, 2, "the driver was refused once and let in once")
        XCTAssertEqual(heard, [#"pi has no counterpart for "/goal ship it": it wasn't sent"#],
                       "the notice waited for the connection that was let in")
    }

    /// The notices a refused connection took go back ahead of newer ones, keep
    /// the newest twenty, and are told to the next attach even when a watcher
    /// is already attached.
    func testNoticesTakenByARefusedConnectionComeBackInOrderAndBounded() async throws {
        var agent = AgentProtocol_V1_AgentID()
        agent.uuid = "a-owed"
        agent.dispatcherURL = "http://dispatcher"
        var spec = AgentProtocol_V1_AgentSpec()
        spec.harness = "echo"
        let core = AgentCore(agent: agent, spec: spec, launch: .echo)
        try await core.start()

        await core.oweBack((1...25).map { "n\($0)" })
        let watching = await core.attach()
        let told = try await Self.firstNotice(watching.changes)
        XCTAssertEqual(told, (6...25).map { "n\($0)" }.joined(separator: "\n"), "the newest twenty, in their order")

        await core.oweBack(["again"])
        let second = await core.attach()
        let backAgain = try await Self.firstNotice(second.changes)
        XCTAssertEqual(backAgain, "again", "told to an attach made while another watcher is attached")

        await core.stop(grace: .milliseconds(200))
        _ = await core.ended()
    }

    private static func firstNotice(_ changes: AsyncStream<WrapperOutput>) async throws -> String? {
        try await withThrowingTaskGroup(of: String?.self) { group in
            group.addTask {
                for await output in changes {
                    if case .notice(let words) = output { return words }
                }
                return nil
            }
            group.addTask {
                try await Task.sleep(for: .seconds(5))
                return nil
            }
            let first = try await group.next() ?? nil
            group.cancelAll()
            return first
        }
    }
}
