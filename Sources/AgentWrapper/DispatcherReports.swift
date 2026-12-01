import AgentProtocol
import Foundation
import GRPCCore
import GRPCNIOTransportHTTP2

/// What the wrapper tells its dispatcher (AGENT_DISPATCHER_URL) of its
/// job: started (with the harness's session), completed, failed, each
/// showing the agent's token (AgentToken). A runner releases a job its
/// wrapper ends without reporting.
public struct DispatcherReports: Sendable {
    /// Where its dispatcher is (DriverAddress).
    public let address: DriverAddress
    let agent: AgentProtocol_V1_AgentID
    let runner: String
    let token: AgentToken

    /// Nil for an address that isn't `http://host:port` or `unix:///path`
    /// (DriverAddress).
    public init?(url: String, agent: AgentProtocol_V1_AgentID, runner: String, token: AgentToken = AgentToken()) {
        guard let address = DriverAddress(url) else { return nil }
        self.address = address
        self.agent = agent
        self.runner = runner
        self.token = token
    }

    public func started(session: String) async throws {
        try await send(.with { $0.started = .with { $0.sessionID = session; $0.runner = runner } })
    }

    public func completed(summary: String) async throws {
        try await send(.with { $0.completed = .with { $0.summary = summary } })
    }

    public func failed(reason: String) async throws {
        try await send(.with { $0.failed = .with { $0.reason = reason } })
    }

    private func send(_ event: AgentProtocol_V1_JobReport) async throws {
        var report = event
        report.agent = agent
        let transport = try HTTP2ClientTransport.Posix(target: address.target, transportSecurity: .plaintext)
        let metadata = token.metadata
        try await withGRPCClient(transport: transport) { client in
            _ = try await AgentProtocol_V1_AgentDispatcher.Client(wrapping: client).report(report, metadata: metadata)
        }
    }
}
