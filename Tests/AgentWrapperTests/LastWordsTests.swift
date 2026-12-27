import AgentProtocol
import Foundation
import XCTest
@testable import AgentWrapper

/// Why a harness ended, in its own last words.
final class LastWordsTests: XCTestCase {
    private func end(_ script: String) async throws -> String {
        let core = AgentCore(agent: .init(), spec: .init(), launch: HarnessLaunch(executable: "/bin/sh", arguments: ["-c", script]))
        try await core.start()
        return await core.ended()
    }

    func testAFailedStartSaysWhy() async throws {
        let why = try await end("echo 'not this' >&2; printf '\\033[31m✗ Not signed in.\\033[0m\\n↳ Run `ori login`.\\n\\n' >&2; exit 1")
        XCTAssertEqual(why, "the harness ended with status 1: ✗ Not signed in. ↳ Run `ori login`.")
    }

    func testAnEndThatSaysNothingIsItsStatusAlone() async throws {
        let failed = try await end("exit 3")
        XCTAssertEqual(failed, "the harness ended with status 3")
        let fine = try await end("echo warning >&2; exit 0")
        XCTAssertEqual(fine, "the harness ended")
    }

    /// As Ori 0.20.5 fails without a key: JSON over several lines.
    func testAnErrorsCodeIsSaidToo() async throws {
        let answer = #"{\n  "ok": false,\n  "error": { "message": "No.", "code": "ORI_CLI_OPENROUTER_CREDENTIAL_MISSING" }\n}\n"#
        let why = try await end("printf '\(answer)'; echo 'Not signed in.' >&2; exit 1")
        XCTAssertEqual(why, "the harness ended with status 1 (ORI_CLI_OPENROUTER_CREDENTIAL_MISSING): Not signed in.")
        let coded = try await end("printf '\(answer)'; exit 1")
        XCTAssertEqual(coded, "the harness ended with status 1 (ORI_CLI_OPENROUTER_CREDENTIAL_MISSING)")
    }

    func testWhatItsProtocolSaysIsNoCode() {
        XCTAssertNil(LastWords.code(Data()))
        XCTAssertNil(LastWords.code(Data((#"{"type":"system"}"# + "\n" + #"{"error":{"code":"A"}}"#).utf8)), "more than the one answer")
        XCTAssertNil(LastWords.code(Data(#"{"error":{"code":"two words"}}"#.utf8)))
    }

    /// A process it left running holds its standard error open: what came
    /// is said after a little, without the rest.
    func testAStreamLeftOpenIsNotWaitedForLong() async {
        let words = LastWords()
        words.add(Data("Out of luck\n".utf8))
        let began = ContinuousClock.now
        let said = await words.said(within: .milliseconds(50))
        XCTAssertEqual(said, ": Out of luck")
        XCTAssertLessThan(ContinuousClock.now - began, .seconds(5))
    }

    func testOnlyTheEndIsKept() {
        XCTAssertNil(LastWords.reason(" \n\n"))
        XCTAssertEqual(LastWords.reason(String(repeating: "a", count: 1000))?.count, LastWords.saidCharacters)
    }
}
