import AgentProtocol

/// What the wrapper says of its agent, as it happens: to its driver, and to
/// whoever watches it.
public enum WrapperOutput: Sendable, Equatable {
    /// A row, new or changed (the same id again replaces it).
    case entry(AgentProtocol_V1_TranscriptEntry)
    /// What it is doing now.
    case state(AgentProtocol_V1_EphemeralState)
    /// The harness's session id, once it has one, or when it changes.
    case sessionID(String)
    /// The agent ended: why.
    case ended(String)
    /// A turn ended in error, not by an interrupt: what the harness said
    /// (WrapperMessage.failure). The state that ends the turn comes after.
    case failure(String)
    /// A side question's answer, or why there is none
    /// (WrapperMessage.side_answer).
    case sideAnswer(AgentProtocol_V1_SideAnswer)
    /// Something for the session's user that isn't a row (what the memory
    /// guard stopped): WrapperMessage.notice.
    case notice(String)
    /// A model change the harness didn't take, and why
    /// (WrapperMessage.model_refused).
    case modelRefused(String, reason: String)
}
