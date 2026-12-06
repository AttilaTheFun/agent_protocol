// agent-wrapper's own version: its release's, said by `agent-wrapper
// --version` and in its hello (WrapperHello.version), so a driver can show
// which wrapper runs a session. tools/ci/propose_release.sh refuses to
// propose a release whose version isn't this one, so the two never part.

public enum WrapperVersion {
    /// The release this source is: MAJOR.MINOR.PATCH.
    public static let current = "0.16.0"
}
