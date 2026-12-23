import AgentProtocol
import Foundation
import Synchronization
#if canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#elseif canImport(Darwin)
import Darwin
#endif

/// The environment variable that turns the extension's approval gate on
/// (`HarnessLaunch.piExtension`): pi's environment, set by `HarnessLaunch.pi`
/// when the agent asks before acting.
public let approvalsVariable = "VISOR_APPROVALS"

/// How a harness is started: its program and arguments, for an agent's
/// spec; or, for `echo`, no program at all (AgentCore answers each message
/// with its words, so a whole flow can be proven without a model).
public struct HarnessLaunch: Sendable, Equatable {
    public var executable: String
    public var arguments: [String]
    /// Added to the harness's environment (the wrapper's, less its token).
    public var environment: [String: String]
    /// For Codex's app server (`codex`): how its thread is started. Nil for
    /// a harness speaking Claude Code's stream JSON.
    public var codex: Codex?
    /// For pi's rpc mode (`pi`): the model and the level its launch named.
    public var pi: Pi?

    public init(executable: String, arguments: [String], environment: [String: String] = [:], codex: Codex? = nil,
                pi: Pi? = nil) {
        self.executable = executable
        self.arguments = arguments
        self.environment = environment
        self.codex = codex
        self.pi = pi
    }

    /// How Codex's thread is started (thread/start, thread/resume).
    public struct Codex: Sendable, Equatable {
        /// "never" when the agent acts; "on-request" when it asks, so
        /// Codex asks before it leaves its sandbox, and the driver answers.
        public var approvalPolicy: String
        /// "danger-full-access" only when the agent acts in a container
        /// (the container being the boundary); else Codex's own
        /// "workspace-write" sandbox, as Visor starts Codex.
        public var sandbox: String

        public init(approvalPolicy: String, sandbox: String) {
            self.approvalPolicy = approvalPolicy
            self.sandbox = sandbox
        }
    }

    /// How pi's thread is started: the model, "provider/id" as pi names one
    /// (empty: pi's own), and the thinking level it was launched with.
    public struct Pi: Sendable, Equatable {
        public var model: String
        public var effort: String

        public init(model: String, effort: String) {
            self.model = model
            self.effort = effort
        }
    }

    /// The agent's MCP server, "visor": `command mcp` (agent-wrapper's own
    /// subcommand, MCPStdio), which reaches the wrapper at `socket`.
    public struct MCP: Sendable, Equatable {
        public var command: String
        public var socket: String

        public init(command: String, socket: String) {
            self.command = command
            self.socket = socket
        }

        /// Claude's `--mcp-config`: the server and where it reaches the
        /// wrapper, nothing secret.
        public var config: String { config(adding: [:]) }

        /// The same, with the job's further servers (AgentSpec.mcp_servers)
        /// beside it: each by its name, its entry the JSON object given; one
        /// that isn't an object is left out, and "visor" stays the wrapper's.
        public func config(adding servers: [String: String]) -> String {
            var all: [String: Any] = [:]
            for (name, entry) in servers where name != "visor" {
                guard let object = try? JSONSerialization.jsonObject(with: Data(entry.utf8)) as? [String: Any] else { continue }
                all[name] = object
            }
            all["visor"] = ["type": "stdio", "command": command, "args": ["mcp"], "env": [mcpSocketVariable: socket]] as [String: Any]
            let data = (try? JSONSerialization.data(withJSONObject: ["mcpServers": all],
                                                    options: [.sortedKeys, .withoutEscapingSlashes])) ?? Data()
            return String(decoding: data, as: UTF8.self)
        }
    }

    /// Claude's permission prompt, when the agent asks before acting: the
    /// MCP server's `approve`, which the wrapper answers (MCPRelay).
    public static let permissionPromptTool = "mcp__visor__approve"

    /// Claude Code's `--effort` levels, as Visor offers them for Claude
    /// (its ClaudeHarness.efforts).
    public static let claudeEfforts = ["low", "medium", "high", "xhigh", "max"]

    /// pi's `--thinking` levels. Another would stop it from starting, so it is
    /// left to pi's own.
    public static let piEfforts = ["off", "minimal", "low", "medium", "high", "xhigh", "max"]

    /// The title the extension's gate asks a tool's approval with: "Visor:
    /// allow bash?". The wrapper reads the tool's name back out of it
    /// (PiClient.approval), so the two halves of the gate agree.
    public static let piApprovalTitle = "Visor: allow "

    /// The pi this is driven against: 1.4.0, the version whose rpc
    /// documentation this is written from. Nothing older is driven: the parts
    /// it needs arrived spread out (`agent_settled` 0.80.4, `aborted` on it
    /// 1.1.0, `registerMcpServer()` and the `prompt` reply's per-input
    /// disposition 0.99.0 — pi's CHANGELOG), and a floor that refuses an older
    /// pi is cheaper than a turn that never ends.
    public static let piSettlesTurn = "1.4.0"

    /// `piSettlesTurn`, as numbers to compare.
    static let piSettlesTurnNumbers: [Int] = numbers(in: piSettlesTurn) ?? []

    /// The built-in echo harness.
    public static let echo = HarnessLaunch(executable: "", arguments: ["echo"])

    public var isEcho: Bool { self == .echo }

    public enum Problem: Error, Equatable, CustomStringConvertible {
        case unsupported(String)
        case notFound(String)
        /// A file the launch brings can't be written: the file, and why.
        case notWritten(String)
        /// A job the launch won't run yet, and why.
        case notDriven(String)

        public var description: String {
            switch self {
            case .unsupported(let harness): "the harness \(harness) isn't supported yet"
            case .notFound(let name): "\(name) isn't on PATH"
            case .notWritten(let why): why
            case .notDriven(let why): why
            }
        }
    }

    /// Claude Code in print mode, talking stream JSON both ways, its stdin
    /// kept open for each turn: `claude -p`, for any harness, is the idea.
    /// With `--include-partial-messages`, so that thinking, words and a
    /// tool's call are known as they begin (ClaudeLine.blockStarted).
    /// With `mcp`, the MCP server "visor" (`--mcp-config`), with the job's
    /// further servers beside it (AgentSpec.mcp_servers), and, when the
    /// agent asks before acting, its `approve` as the permission prompt;
    /// when it acts, `--permission-mode bypassPermissions`. The spec's
    /// effort as `--effort`, when it is one of `claudeEfforts` (another
    /// would stop Claude from starting, so it is left to Claude's default).
    /// A resumed session the same. `program` overrides where `claude` is
    /// (a test's stand-in).
    public static func claude(_ spec: AgentProtocol_V1_AgentSpec, program: String? = nil, mcp: MCP? = nil,
                              path: String? = ProcessInfo.processInfo.environment["PATH"]) throws(Problem) -> HarnessLaunch {
        guard let executable = program ?? locate("claude", path: path) else { throw .notFound("claude") }
        var arguments = ["-p", "--input-format", "stream-json", "--output-format", "stream-json", "--verbose",
                         "--include-partial-messages"]
        if !spec.model.isEmpty { arguments += ["--model", spec.model] }
        if claudeEfforts.contains(spec.effort) { arguments += ["--effort", spec.effort] }
        if !spec.resumeSessionID.isEmpty {
            arguments += ["--resume", spec.resumeSessionID]
            // A fork: the conversation copied under an id of its own (a
            // branch from a message of it), which Claude says as it begins.
            if spec.forkSession {
                if !spec.forkAt.isEmpty { arguments += ["--resume-session-at", spec.forkAt] }
                arguments += ["--fork-session"]
            }
        }
        var environment: [String: String] = [:]
        if let mcp {
            arguments += ["--mcp-config", mcp.config(adding: spec.mcpServers)]
            environment[mcpSocketVariable] = mcp.socket
            if !spec.skipPermissions { arguments += ["--permission-prompt-tool", permissionPromptTool] }
        }
        if spec.skipPermissions { arguments += ["--permission-mode", "bypassPermissions"] }
        return HarnessLaunch(executable: executable, arguments: arguments, environment: environment)
    }

    /// Codex's app server, `codex app-server`, JSON-RPC a line on stdio, with
    /// Codex's questions to the user (CodexClient.questionArguments) and, with
    /// `mcp`, the MCP server "visor" (`-c mcp_servers.visor.…`, nothing secret,
    /// and AGENT_MCP_SOCKET in its environment too). The model, the effort and
    /// a resumed thread are the thread's and its turns' (CodexClient), not
    /// flags. Its sandbox is full access only when it acts in a container
    /// (`contained`). `program` overrides where `codex` is (a test's
    /// stand-in).
    public static func codex(_ spec: AgentProtocol_V1_AgentSpec, program: String? = nil, mcp: MCP? = nil,
                             contained: Bool = inContainer(),
                             path: String? = ProcessInfo.processInfo.environment["PATH"]) throws(Problem) -> HarnessLaunch {
        guard let executable = program ?? locate("codex", path: path) else { throw .notFound("codex") }
        var arguments = ["app-server"] + CodexClient.questionArguments
        var environment: [String: String] = [:]
        if let mcp {
            arguments += ["-c", "mcp_servers.visor.command=\(toml(mcp.command))",
                          "-c", "mcp_servers.visor.args=[\(toml("mcp"))]",
                          "-c", "mcp_servers.visor.env={\(mcpSocketVariable)=\(toml(mcp.socket))}"]
            environment[mcpSocketVariable] = mcp.socket
        }
        arguments += codexServers(spec.mcpServers)
        let settings = Codex(approvalPolicy: spec.skipPermissions ? "never" : "on-request",
                             sandbox: spec.skipPermissions && contained ? "danger-full-access" : "workspace-write")
        return HarnessLaunch(executable: executable, arguments: arguments, environment: environment, codex: settings)
    }

    /// The spec's further MCP servers as Codex takes them (`-c
    /// mcp_servers.<name>.…`), in their names' order: each an HTTP server
    /// (its entry's `url`), with its bearer token read from the variable its
    /// entry names (`bearerTokenEnvVar`, Codex's `bearer_token_env_var`),
    /// so no token is on its command line. "visor" stays the wrapper's own;
    /// a name that isn't a plain TOML key, an entry with no `url`, or a
    /// variable that isn't a plain name is left out.
    static func codexServers(_ servers: [String: String]) -> [String] {
        let plain = { (word: String) in
            !word.isEmpty && word.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_" || $0 == "-") }
        }
        var arguments: [String] = []
        for name in servers.keys.sorted() where name != "visor" && plain(name) {
            guard let object = try? JSONSerialization.jsonObject(with: Data((servers[name] ?? "").utf8)) as? [String: Any],
                  let url = object["url"] as? String, !url.isEmpty else { continue }
            arguments += ["-c", "mcp_servers.\(name).url=\(toml(url))"]
            if let variable = object["bearerTokenEnvVar"] as? String, plain(variable), !variable.contains("-") {
                arguments += ["-c", "mcp_servers.\(name).bearer_token_env_var=\(toml(variable))"]
            }
        }
        return arguments
    }
    /// pi's rpc mode, `pi --mode rpc`: JSONL both ways on stdio, one process
    /// per session. `--session-id` opens the session or creates it, so a new
    /// session and a resumed one are one line; `--fork` copies a whole one
    /// under a new id, and a fork from a point is refused until it can't leave
    /// the agent in the session it copies. The model and the effort are flags.
    /// With `mcp`, the extension `-e` loads
    /// (piExtension), which registers the wrapper's server "visor" as a stdio
    /// one: pi reaches MCP over stdio or streamable HTTP, never a unix socket.
    /// `program` overrides where `pi` is (a test's stand-in). Its version is
    /// read (`--version`) before anything is opened: one older than
    /// `piSettlesTurn` is not the rpc this drives, and is refused.
    public static func pi(_ spec: AgentProtocol_V1_AgentSpec, program: String? = nil, mcp: MCP? = nil,
                          path: String? = ProcessInfo.processInfo.environment["PATH"]) throws(Problem) -> HarnessLaunch {
        // A fork from a point opens the session forked from and asks pi for
        // the branch (PiClient.open), and pi can refuse it then: the agent
        // would run on in the conversation it was meant to copy, not leave it
        // as it was (common.proto's fork). Refused here, before pi opens
        // anything, until a fork that fails ends the agent.
        guard !(spec.forkSession && !spec.forkAt.isEmpty) else {
            throw .notDriven("a pi fork from a point isn't driven yet: fork the whole session, or resume it")
        }
        guard let executable = program ?? locate("pi", path: path) else { throw .notFound("pi") }
        // A turn ends at `agent_settled`, which an older pi's rpc doesn't carry:
        // every turn there would stay open, so it isn't driven at all.
        guard let version = Self.version(of: executable) else {
            throw .notDriven("what version `\(executable) --version` says couldn't be read, and the wrapper needs \(piSettlesTurn) or later: its rpc carries what is driven here")
        }
        guard !Self.isOlder(version, than: Self.piSettlesTurnNumbers) else {
            throw .notDriven("pi \(Self.spelled(version)) is older than \(piSettlesTurn), the version this is driven against (its rpc settles a turn and registers MCP): upgrade pi")
        }
        var arguments = ["--mode", "rpc"]
        if spec.resumeSessionID.isEmpty {
            arguments += ["--session-id", UUID().uuidString.lowercased()]
        } else if spec.forkSession, spec.forkAt.isEmpty {
            arguments += ["--fork", spec.resumeSessionID, "--session-id", UUID().uuidString.lowercased()]
        } else {
            arguments += ["--session-id", spec.resumeSessionID]
        }
        if !spec.model.isEmpty { arguments += ["--model", spec.model] }
        if piEfforts.contains(spec.effort) { arguments += ["--thinking", spec.effort] }
        var environment: [String: String] = [:]
        if let mcp {
            // The built-in MCP support is asked for by name: a settings file
            // that turned it off (`-builtin:mcp`) or an adapter extension
            // replacing it would leave the registration below unconnected.
            arguments += ["-e", "builtin:mcp", "-e", try writePiExtension(command: mcp.command, socket: mcp.socket)]
            environment[mcpSocketVariable] = mcp.socket
        }
        // The agent asks before acting: the extension's gate is on, and the
        // wrapper asks the driver about each dialog it raises. An agent that
        // skips permissions asks nothing, and its environment says so: the
        // same file, loaded, with no gate in it.
        if !spec.skipPermissions { environment[approvalsVariable] = "1" }
        let level = piEfforts.contains(spec.effort) ? spec.effort : ""
        return HarnessLaunch(executable: executable, arguments: arguments, environment: environment,
                             pi: Pi(model: spec.model, effort: level))
    }

    /// The extension pi is given (`-e`): pi reaches MCP servers over stdio or
    /// streamable HTTP and not the wrapper's unix socket (docs/mcp.md), so the
    /// wrapper's own `mcp` subcommand is registered as a stdio server,
    /// as Codex's launch writes `mcp_servers.visor` for itself. Plain
    /// JavaScript, with nothing to import, so it loads wherever pi is
    /// installed; the user's own servers and extensions load beside it, and
    /// their configuration is never written. A server the user configured
    /// under the same name, "visor", wins over it (pi says so in `/mcp`).
    ///
    /// With `VISOR_APPROVALS=1` (the agent asks before acting,
    /// `HarnessLaunch.pi`) the same file also holds pi's gate: a `tool_call`
    /// handler that never asks for the read-only builtins and asks the
    /// driver's approval of every other call through `ctx.ui.confirm`, which
    /// the wrapper answers (`PiClient`). What isn't allowed is blocked with
    /// pi's reason, and a dialog that fails blocks too: nothing runs unseen.
    public static func piExtension(command: String, socket: String) -> String {
        """
        // Written by agent-wrapper: its MCP server "visor", as a stdio server
        // (pi reaches MCP over stdio or HTTP, not a unix socket), and, when
        // \(approvalsVariable) is 1, the gate that asks before a tool that
        // isn't read-only.
        export default function (pi) {
          pi.registerMcpServer("visor", {
            command: \(json(command)),
            args: ["mcp"],
            env: { \(mcpSocketVariable): \(json(socket)) },
          });
          if (process.env.\(approvalsVariable) !== "1") return;
          // Read-only builtins never ask. Every other tool does, and a dialog
          // that fails (or an answer that isn't a yes) blocks the call: the
          // gate fails closed.
          const readOnly = ["read", "ls", "grep", "find"];
          const line = (value) => (typeof value === "string" ? value.slice(0, 200) : "");
          const about = (input) => {
            if (!input || typeof input !== "object") return "";
            for (const key of ["command", "file_path", "path", "pattern", "query", "url"]) {
              const said = line(input[key]);
              if (said) return said;
            }
            for (const key of Object.keys(input).sort()) {
              const said = line(input[key]);
              if (said) return said;
            }
            return "";
          };
          pi.on("tool_call", async (event, ctx) => {
            const name = String((event && event.toolName) || "tool");
            if (readOnly.includes(name)) return undefined;
            let allowed = false;
            try {
              allowed = await ctx.ui.confirm("\(piApprovalTitle)" + name + "?", about(event.input) || name);
            } catch (error) {
              allowed = false;
            }
            if (allowed === true) return undefined;
            return { block: true, reason: "Denied by the user" };
          });
        }

        """
    }

    /// The generated extensions' folders: one a write, `removePiExtension`'s to
    /// remove.
    private static let piExtensionFolders = Mutex<[String]>([])

    /// A new folder for the extension: `mkdtemp`'s, under the temporary
    /// folder, this wrapper's alone (0700), so that one already there is never
    /// written into. Kept, for `removePiExtension`.
    static func makePiExtensionFolder() throws(Problem) -> String {
        var template = Array(FileManager.default.temporaryDirectory.appendingPathComponent("agent-wrapper-XXXXXX").path.utf8CString)
        guard let made = template.withUnsafeMutableBufferPointer({ mkdtemp($0.baseAddress!) }) else {
            throw .notWritten("a folder for pi's MCP extension couldn't be made under \(FileManager.default.temporaryDirectory.path)")
        }
        let folder = String(cString: made)
        piExtensionFolders.withLock { $0.append(folder) }
        return folder
    }

    /// The extension's file, written in a new folder of its own (the folder
    /// 0700, the file 0600) and returned: its path.
    static func writePiExtension(command: String, socket: String) throws(Problem) -> String {
        let file = try makePiExtensionFolder() + "/visor-mcp.js"
        do {
            try Data(piExtension(command: command, socket: socket).utf8).write(to: URL(fileURLWithPath: file))
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file)
        } catch {
            throw .notWritten("the extension pi's MCP server comes from can't be written (\(file)): \(error)")
        }
        return file
    }

    /// The generated extensions, gone: as the wrapper ends.
    public static func removePiExtension() {
        let folders = piExtensionFolders.withLock { folders in
            defer { folders.removeAll() }
            return folders
        }
        for folder in folders { try? FileManager.default.removeItem(atPath: folder) }
    }

    /// `value` as a JavaScript string literal: JSON's escapes are
    /// JavaScript's.
    static func json(_ value: String) -> String {
        let data = (try? JSONSerialization.data(withJSONObject: [value], options: [.withoutEscapingSlashes])) ?? Data("[\"\"]".utf8)
        return String(String(decoding: data, as: UTF8.self).dropFirst().dropLast())
    }

    /// Whether the wrapper runs in a container: said by whoever started it
    /// (AGENT_IN_CONTAINER, or VISOR_IN_CONTAINER as Visor's runners say
    /// it, "1" for yes), else the marker Docker or Podman leave. Apple's
    /// container leaves none, so its runners are to say.
    public static func inContainer(environment: [String: String] = ProcessInfo.processInfo.environment) -> Bool {
        if let said = environment["AGENT_IN_CONTAINER"] ?? environment["VISOR_IN_CONTAINER"] { return said == "1" }
        return FileManager.default.fileExists(atPath: "/.dockerenv") || FileManager.default.fileExists(atPath: "/run/.containerenv")
    }

    /// A TOML basic string.
    static func toml(_ value: String) -> String {
        "\"" + value.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
    }

    /// The launch for `spec`'s harness ("claude" when it names none).
    public static func `for`(_ spec: AgentProtocol_V1_AgentSpec, claudeProgram: String? = nil, codexProgram: String? = nil,
                             piProgram: String? = nil, mcp: MCP? = nil) throws(Problem) -> HarnessLaunch {
        switch spec.harness {
        case "claude", "": try claude(spec, program: claudeProgram, mcp: mcp)
        case "codex": try codex(spec, program: codexProgram, mcp: mcp)
        case "pi": try pi(spec, program: piProgram, mcp: mcp)
        case "echo": .echo
        default: throw .unsupported(spec.harness)
        }
    }

    /// The harness's environment: the wrapper's, without the handover of
    /// the agent's token (AGENT_TOKEN_FD, AGENT_TOKEN_FILE, AGENT_TOKEN),
    /// which is the wrapper's to show, not the harness's to be handed. The
    /// wrapper unsets them too (AgentToken.removeFromEnvironment). The
    /// approval gate's variable is the launch's alone to set, never
    /// inherited: an auto-mode session must load the extension with no gate
    /// even if the wrapper itself was started with one in its environment.
    public static func environment(from wrapper: [String: String]) -> [String: String] {
        wrapper.filter { !TokenHandover.variables.contains($0.key) && $0.key != approvalsVariable }
    }

    /// This program's own path, for Claude to start it as its MCP server.
    public static func ownPath() -> String {
        if let linked = try? FileManager.default.destinationOfSymbolicLink(atPath: "/proc/self/exe") { return linked }
        return Bundle.main.executablePath ?? CommandLine.arguments[0]
    }

    /// What `program` says its version is (`--version`, "1.4.0"): its numbers,
    /// or nil when it won't say. Its stdin is the null device, not the
    /// wrapper's, and it has `versionTimeout`: a program that waits on its
    /// input or hangs is no version at all, and is terminated.
    static func version(of program: String) -> [Int]? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: program)
        process.arguments = ["--version"]
        let said = Pipe()
        process.standardOutput = said
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        let ended = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in ended.signal() }
        guard (try? process.run()) != nil else { return nil }
        guard ended.wait(timeout: .now() + Self.versionTimeout) == .success else {
            process.terminate()
            return nil
        }
        let output = said.fileHandleForReading.readDataToEndOfFile()
        guard process.terminationStatus == 0 else { return nil }
        return numbers(in: String(decoding: output, as: UTF8.self))
    }

    /// How long a program has to say its version: a few seconds, well past a
    /// `--version` that works.
    static let versionTimeout: DispatchTimeInterval = .seconds(5)

    /// The first version a string holds: "pi 1.4.0" is [1, 4, 0].
    static func numbers(in said: String) -> [Int]? {
        for word in said.split(whereSeparator: { !($0.isNumber || $0 == ".") }) where word.contains(where: \.isNumber) {
            let parts = word.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
            let numbers = parts.compactMap(Int.init)
            if numbers.count == parts.count, !numbers.isEmpty { return numbers }
        }
        return nil
    }

    /// Whether `version` is below `floor`, place by place: 8.9 is below 8.10.
    static func isOlder(_ version: [Int], than floor: [Int]) -> Bool {
        for place in 0..<max(version.count, floor.count) {
            let mine = place < version.count ? version[place] : 0
            let theirs = place < floor.count ? floor[place] : 0
            if mine != theirs { return mine < theirs }
        }
        return false
    }

    /// `version` as a person reads it: "1.4.0".
    static func spelled(_ version: [Int]) -> String {
        version.map(String.init).joined(separator: ".")
    }

    /// Where `name` is on `path`, if anywhere.
    static func locate(_ name: String, path: String?) -> String? {
        for folder in (path ?? "/usr/local/bin:/usr/bin:/bin").split(separator: ":") {
            let candidate = "\(folder)/\(name)"
            if FileManager.default.isExecutableFile(atPath: candidate) { return candidate }
        }
        return nil
    }
}
