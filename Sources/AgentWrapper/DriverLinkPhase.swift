import Synchronization

/// Whether the wrapper's line to its driver still has the agent's end to
/// tell, for the program to wait for before it exits.
final class DriverLinkPhase: Sendable {
    enum Phase { case neverOpen, open, closed }

    private let phase = Mutex(Phase.neverOpen)

    var now: Phase {
        get { phase.withLock { $0 } }
        set { phase.withLock { $0 = newValue } }
    }
}
