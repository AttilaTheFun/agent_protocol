/// The wrapper's side of a harness that speaks JSON-RPC, a line at a time,
/// on its stdin and stdout, and stays up between turns: Codex's app server
/// (CodexClient), or an agent of the Agent Client Protocol (ACPClient).
/// Each step gives the lines to write to the harness, in order; what it
/// says comes back as events for AgentCore.
protocol HarnessClient: Sendable {
    typealias Event = CodexClient.Event

    /// The harness's name, as people know it.
    var name: String { get }
    /// The first lines: a session of its own, or `resume`'s, or a copy of
    /// that one (`fork`), up to `at` for a branch.
    mutating func open(resume: String, fork: Bool, at: String) -> [String]
    /// Whether it takes turns now: one that doesn't says when it does
    /// (Event.ready), and what is sent until then waits.
    var isReady: Bool { get }
    /// The conversation asked for again, one refused for now.
    mutating func openAgain() -> [String]
    mutating func turn(_ text: String) -> [String]
    mutating func interrupt() -> [String]
    /// A slash command the harness takes as a request rather than as words
    /// of a turn; nil when it's the agent's to read.
    mutating func command(_ text: String) -> (lines: [String], notice: String?)?
    /// The model and effort from the next turn on; an empty one stays.
    mutating func change(model: String, effort: String) -> [String]
    mutating func answer(_ id: String, _ decision: MCPRelay.Decision) -> [String]
    mutating func askSide(id: String, question: String, earlier: [(question: String, answer: String)]) -> (lines: [String], failure: String?)
    mutating func take(_ line: String) -> (events: [Event], lines: [String])
}

extension HarnessClient {
    var isReady: Bool { true }
    mutating func openAgain() -> [String] { [] }
}

extension CodexClient: HarnessClient {
    var name: String { "Codex" }

    mutating func command(_ text: String) -> (lines: [String], notice: String?)? {
        CodexCommand(text).map { self.command($0) }
    }

    /// Both go with the next `turn/start`.
    mutating func change(model: String, effort: String) -> [String] {
        if !model.isEmpty { settings.model = model }
        if !effort.isEmpty { settings.effort = effort }
        return []
    }
}
