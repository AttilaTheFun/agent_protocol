import Foundation

/// A slash command sent to a Codex agent, as Codex's own terminal takes it:
/// its app server takes these as requests, not as words of a turn, so the
/// wrapper makes them (CodexClient.command). Anything else starting with a
/// slash goes to the agent as typed. Ported from Visor's CodexCommand.
public enum CodexCommand: Sendable, Equatable {
    /// `/goal`: where the goal stands.
    case showGoal
    /// `/goal <objective>`: Codex works toward it, turn after turn, until
    /// it is met.
    case setGoal(String)
    case clearGoal
    case pauseGoal
    case resumeGoal
    /// `/compact`: the conversation summarized, to free the context.
    case compact
    /// `/review [instructions]`: a review of the uncommitted changes, or
    /// of what the instructions say.
    case review(String?)

    public init?(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("/") else { return nil }
        let name = trimmed.dropFirst().prefix { !$0.isWhitespace }
        let rest = trimmed.dropFirst(name.count + 1).trimmingCharacters(in: .whitespacesAndNewlines)
        switch name {
        case "goal":
            switch rest {
            case "": self = .showGoal
            case "clear": self = .clearGoal
            case "pause": self = .pauseGoal
            case "resume": self = .resumeGoal
            default: self = .setGoal(rest)
            }
        case "compact": self = .compact
        case "review": self = .review(rest.isEmpty ? nil : rest)
        default: return nil
        }
    }
}
