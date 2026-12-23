// A state in a few words: what a session's user would read of it, for the
// tests that compare the states a turn told.

import AgentProtocol

enum Said {
    /// A state in a few words: "idle", "busy", "thinking", "responding",
    /// "tool Bash: ls".
    static func said(_ state: AgentProtocol_V1_EphemeralState) -> String {
        guard state.busy else { return "idle" }
        if let tool = state.tools.last { return "tool " + tool.label }
        if state.thinking { return "thinking" }
        if state.responding { return "responding" }
        return "busy"
    }
}
