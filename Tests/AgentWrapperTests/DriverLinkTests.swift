// The wrapper's line to its driver, against a driver played here over
// gRPC on loopback: the wrapper says who it is, then its rows; the driver
// sends a message; the agent's answer comes up the same stream.

import AgentProtocol
import AgentWrapper
import Foundation
import GRPCCore
import GRPCNIOTransportHTTP2
import Synchronization
import XCTest

/// A driver that greets each wrapper with one message, and keeps what it hears.
final class TestDriver: AgentProtocol_V1_AgentDriver.SimpleServiceProtocol {
    let heard = Mutex<[AgentProtocol_V1_WrapperMessage]>([])

    func connect(request: RPCAsyncSequence<AgentProtocol_V1_WrapperMessage, any Error>,
                 response: RPCWriter<AgentProtocol_V1_DriverMessage>, context: ServerContext) async throws {
        for try await message in request {
            heard.withLock { $0.append(message) }
            if case .hello = message.message {
                try await response.write(.with { $0.send = .with { $0.id = "d1"; $0.text = "hello from the driver" } })
            }
        }
    }

    /// A resumed session's conversation: its file in two pieces, and a
    /// memory file; for agent "a3" only, its places for the folder asked.
    func conversation(request: AgentProtocol_V1_ConversationRequest, response: RPCWriter<AgentProtocol_V1_ConversationFile>,
                      context: ServerContext) async throws {
        guard request.agent.uuid == "a3" else { return }
        let project = "projects/" + request.workingDirectory.replacingOccurrences(of: "/", with: "-")
        try await response.write(.with { $0.place = "\(project)/s1.jsonl"; $0.data = Data("{\"a\":1}\n".utf8) })
        try await response.write(.with { $0.place = "\(project)/s1.jsonl"; $0.data = Data("{\"b\":2}\n".utf8); $0.last = true })
        try await response.write(.with { $0.place = "\(project)/memory/MEMORY.md"; $0.data = Data("- a memory\n".utf8); $0.last = true })
    }

    /// No hand-back here: as a driver that predates ReturnConversation.
    func returnConversation(request: RPCAsyncSequence<AgentProtocol_V1_ReturnedConversation, any Error>,
                            context: ServerContext) async throws -> AgentProtocol_V1_ReturnedConversationAck {
        throw RPCError(code: .unimplemented, message: "no ReturnConversation")
    }

    var answered: Bool {
        heard.withLock { messages in
            messages.contains { message in
                if case .entries(let rows) = message.message { return rows.entries.contains { $0.text == "echo: hello from the driver" } }
                return false
            }
        }
    }
}

final class DriverLinkTests: XCTestCase {
    func testTheWrapperGreetsItsDriverAndTheAgentAnswersItsMessage() async throws {
        let driver = TestDriver()
        let transport = HTTP2ServerTransport.Posix(address: .ipv4(host: "127.0.0.1", port: 0), transportSecurity: .plaintext)
        try await withGRPCServer(transport: transport, services: [driver]) { server in
            let address = try await transport.listeningAddress
            let port = try XCTUnwrap(address.ipv4?.port)
            var spec = AgentProtocol_V1_AgentSpec()
            spec.harness = "claude"
            spec.title = "Linked"
            var agent = AgentProtocol_V1_AgentID()
            agent.uuid = "a2"
            agent.dispatcherURL = "http://dispatcher"
            let core = AgentCore(agent: agent, spec: spec, launch: HarnessLaunch(executable: FakeClaude.path, arguments: []))
            try await core.start()
            let link = try XCTUnwrap(DriverLink(url: "http://127.0.0.1:\(port)", core: core, hostName: "test-host"))
            let linking = Task { await link.run() }
            for _ in 0..<200 where !driver.answered { try await Task.sleep(for: .milliseconds(50)) }
            XCTAssertTrue(driver.answered, "the agent's answer to the driver's message came up the stream")
            let hello = driver.heard.withLock { $0.first }
            guard case .hello(let said) = hello?.message else { return XCTFail("the first message is the hello") }
            XCTAssertEqual(said.agent.uuid, "a2")
            XCTAssertEqual(said.spec.title, "Linked")
            XCTAssertEqual(said.hostName, "test-host")
            XCTAssertEqual(said.version, WrapperVersion.current, "its own version, in its hello")
            XCTAssertEqual(said.protocol, 5, "it takes a hand-back, a model change live, a side question and a memory limit")
            await core.stop(grace: .milliseconds(200))
            _ = await core.ended()
            await linking.value
            server.beginGracefulShutdown()
        }
    }

    /// An agent that ended before its driver was ever reached (its harness
    /// failed at once): the driver is still told, and why, and the line is
    /// then done, so the program can exit.
    func testAnEndBeforeTheFirstConnectionIsStillTold() async throws {
        let driver = TestDriver()
        let transport = HTTP2ServerTransport.Posix(address: .ipv4(host: "127.0.0.1", port: 0), transportSecurity: .plaintext)
        try await withGRPCServer(transport: transport, services: [driver]) { server in
            let address = try await transport.listeningAddress
            let port = try XCTUnwrap(address.ipv4?.port)
            var agent = AgentProtocol_V1_AgentID()
            agent.uuid = "a4"
            let core = AgentCore(agent: agent, spec: .with { $0.harness = "claude" }, launch: HarnessLaunch(executable: "/bin/false", arguments: []))
            try await core.start()
            let why = await core.ended()
            let link = try XCTUnwrap(DriverLink(url: "http://127.0.0.1:\(port)", core: core, hostName: "test-host"))
            let linking = Task { await link.run() }
            let began = ContinuousClock.now
            await link.endTold(within: .seconds(10))
            XCTAssertLessThan(ContinuousClock.now - began, .seconds(8), "told, not given up on")
            let told = driver.heard.withLock { $0.compactMap { if case .ended(let words) = $0.message { words } else { nil } } }
            XCTAssertEqual(told, [why])
            await linking.value
            server.beginGracefulShutdown()
        }
        // No driver there: given up on in time.
        let core = AgentCore(agent: .init(), spec: .with { $0.harness = "claude" }, launch: HarnessLaunch(executable: "/bin/false", arguments: []))
        try await core.start()
        _ = await core.ended()
        let link = try XCTUnwrap(DriverLink(url: "unix:///tmp/nobody-\(UUID().uuidString.prefix(8)).sock", core: core, hostName: "test-host"))
        let linking = Task { await link.run() }
        let began = ContinuousClock.now
        await link.endTold(within: .milliseconds(300))
        XCTAssertLessThan(ContinuousClock.now - began, .seconds(3))
        linking.cancel()
        await linking.value
    }

    /// What a driver missed comes before the end: the rows (a message begun
    /// among them, by its own id), then the state (what still waits), then
    /// that it ended. So it can tell what was never begun.
    func testTheRowsAndWhatWaitsAreToldBeforeTheEnd() async throws {
        let driver = TestDriver()
        let transport = HTTP2ServerTransport.Posix(address: .ipv4(host: "127.0.0.1", port: 0), transportSecurity: .plaintext)
        try await withGRPCServer(transport: transport, services: [driver]) { server in
            let address = try await transport.listeningAddress
            let port = try XCTUnwrap(address.ipv4?.port)
            let core = AgentCore(agent: .with { $0.uuid = "a5" }, spec: .with { $0.harness = "claude" },
                                 launch: HarnessLaunch(executable: FakeClaude.interruptible, arguments: []))
            try await core.start()
            await core.send(id: "m1", text: "slow first")
            await core.send(id: "m2", text: "second")
            await core.stop(grace: .milliseconds(200))
            _ = await core.ended()
            let link = try XCTUnwrap(DriverLink(url: "http://127.0.0.1:\(port)", core: core, hostName: "test-host"))
            let linking = Task { await link.run() }
            await link.endTold(within: .seconds(10))
            await linking.value
            let told = driver.heard.withLock { heard in
                heard.compactMap { message -> String? in
                    switch message.message {
                    case .entries(let rows): "rows " + rows.entries.filter { $0.role == .user }.map(\.id).joined(separator: ",")
                    case .state(let state): "waits " + state.queued.joined(separator: ",")
                    case .ended: "ended"
                    default: nil
                    }
                }
            }
            XCTAssertEqual(told, ["rows m1", "waits second", "ended"])
            server.beginGracefulShutdown()
        }
    }

    /// A native session's wrapper reaches its driver at a socket file
    /// (`unix:///path`), as Visor gives it one: the same stream, no port.
    func testTheWrapperReachesItsDriverAtASocketFile() async throws {
        let folder = URL(fileURLWithPath: "/tmp/dl-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let path = folder.appendingPathComponent("driver.sock").path
        let driver = TestDriver()
        let transport = HTTP2ServerTransport.Posix(address: .unixDomainSocket(path: path), transportSecurity: .plaintext)
        try await withGRPCServer(transport: transport, services: [driver]) { server in
            _ = try await transport.listeningAddress
            var spec = AgentProtocol_V1_AgentSpec()
            spec.harness = "claude"
            var agent = AgentProtocol_V1_AgentID()
            agent.uuid = "a3"
            agent.dispatcherURL = "unix://" + path
            let core = AgentCore(agent: agent, spec: spec, launch: HarnessLaunch(executable: FakeClaude.path, arguments: []))
            try await core.start()
            let link = try XCTUnwrap(DriverLink(url: "unix://" + path, core: core, hostName: "test-host"))
            XCTAssertEqual(link.address.description, path)
            let linking = Task { await link.run() }
            for _ in 0..<200 where !driver.answered { try await Task.sleep(for: .milliseconds(50)) }
            XCTAssertTrue(driver.answered, "the agent's answer came up the stream over the socket file")
            await core.stop(grace: .milliseconds(200))
            _ = await core.ended()
            await linking.value
            server.beginGracefulShutdown()
        }
    }

    func testOnlyAPlainHTTPAddressIsADriver() {
        let core = AgentCore(agent: .init(), spec: .init(), launch: HarnessLaunch(executable: "/bin/true", arguments: []))
        XCTAssertNil(DriverLink(url: "https://example.com", core: core, hostName: "h"))
        XCTAssertNil(DriverLink(url: "not a url", core: core, hostName: "h"))
        XCTAssertNil(DriverLink(url: "unix://relative/driver.sock", core: core, hostName: "h"), "a socket's path is absolute")
        XCTAssertNil(DriverLink(url: "unix:", core: core, hostName: "h"))
        XCTAssertEqual(DriverLink(url: "http://visor.local:7433", core: core, hostName: "h")?.address.place, .tcp(host: "visor.local", port: 7433))
        XCTAssertEqual(DriverLink(url: "unix:///tmp/visor/driver.sock", core: core, hostName: "h")?.address.place, .socket(path: "/tmp/visor/driver.sock"))
    }
}
