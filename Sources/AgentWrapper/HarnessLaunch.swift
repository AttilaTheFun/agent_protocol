import AgentProtocol
import Foundation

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
    /// For an agent of the Agent Client Protocol (`antigravity`).
    public var acp: ACP?

    public init(executable: String, arguments: [String], environment: [String: String] = [:], codex: Codex? = nil, acp: ACP? = nil) {
        self.executable = executable
        self.arguments = arguments
        self.environment = environment
        self.codex = codex
        self.acp = acp
    }

    /// How an ACP agent's session is made (session/new, session/resume).
    public struct ACP: Sendable, Equatable {
        /// The agent's name, as people know it.
        public var name: String
        /// Its MCP servers, as the protocol's JSON (`mcpServers`).
        public var servers: String
        /// Those left out of them, by name, as they need a token.
        public var leftOut: [String]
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

    /// The built-in echo harness.
    public static let echo = HarnessLaunch(executable: "", arguments: ["echo"])

    public var isEcho: Bool { self == .echo }

    public enum Problem: Error, Equatable, CustomStringConvertible {
        case unsupported(String)
        case notFound(String)

        public var description: String {
            switch self {
            case .unsupported(let harness): "the harness \(harness) isn't supported yet"
            case .notFound(let name): "\(name) isn't on PATH"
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

    /// Codex's app server, `codex app-server`, JSON-RPC a line on stdio, as
    /// Visor's CodexAppServerProcess starts it: with Codex's questions to
    /// the user (CodexClient.questionArguments) and, with `mcp`, the MCP
    /// server "visor" (`-c mcp_servers.visor.…`, nothing secret, and
    /// AGENT_MCP_SOCKET in its environment too). The model, the effort and
    /// a resumed thread are the thread's and its turns' (CodexClient), not
    /// flags. When it acts, the servers given here are approved
    /// (`codexApproves`). Its sandbox is full access only when it acts in a
    /// container (`contained`). `program` overrides where `codex` is (a test's
    /// stand-in).
    public static func codex(_ spec: AgentProtocol_V1_AgentSpec, program: String? = nil, mcp: MCP? = nil,
                             contained: Bool = inContainer(),
                             path: String? = ProcessInfo.processInfo.environment["PATH"]) throws(Problem) -> HarnessLaunch {
        guard let executable = program ?? locate("codex", path: path) else { throw .notFound("codex") }
        var arguments = ["app-server"] + CodexClient.questionArguments
        // Native sessions use the host's network while Codex still limits
        // file writes to the workspace. Leave container networking alone.
        if !contained {
            arguments += ["-c", "sandbox_workspace_write.network_access=true"]
        }
        var environment: [String: String] = [:]
        if let mcp {
            arguments += ["-c", "mcp_servers.visor.command=\(toml(mcp.command))",
                          "-c", "mcp_servers.visor.args=[\(toml("mcp"))]",
                          "-c", "mcp_servers.visor.env={\(mcpSocketVariable)=\(toml(mcp.socket))}"]
            if spec.skipPermissions { arguments += codexApproves("visor") }
            environment[mcpSocketVariable] = mcp.socket
        }
        arguments += codexServers(spec.mcpServers, approved: spec.skipPermissions)
        let settings = Codex(approvalPolicy: spec.skipPermissions ? "never" : "on-request",
                             sandbox: spec.skipPermissions && contained ? "danger-full-access" : "workspace-write")
        return HarnessLaunch(executable: executable, arguments: arguments, environment: environment, codex: settings)
    }

    /// Antigravity's CLI, `agy acp`, as an agent of the Agent Client
    /// Protocol (ACPClient), in a process of its own for each session. It is
    /// Google's program as it is: it signs in by itself, keeps its own
    /// sign-in, and nothing here reads or changes what it sends. Its
    /// telemetry is always off. `AGENT_ANTIGRAVITY_DIR` in the wrapper's
    /// environment is where it keeps its files (its own place without). The
    /// model, the effort and a resumed session are the session's
    /// (ACPClient), not flags.
    public static func antigravity(_ spec: AgentProtocol_V1_AgentSpec, program: String? = nil, mcp: MCP? = nil,
                                   environment: [String: String] = ProcessInfo.processInfo.environment) throws(Problem) -> HarnessLaunch {
        // The protocol copies a session whole: from the middle, it would be another conversation than asked for.
        guard !spec.forkSession || spec.forkAt.isEmpty else { throw .unsupported("antigravity from the middle of a conversation") }
        guard let executable = program ?? locate("agy", path: environment["PATH"]) else { throw .notFound("agy") }
        var arguments = ["acp", "--process-per-session", "--disable-telemetry"]
        if let folder = environment["AGENT_ANTIGRAVITY_DIR"], !folder.isEmpty { arguments += ["--gemini-dir", folder] }
        return HarnessLaunch(executable: executable, arguments: arguments, environment: mcp.map { [mcpSocketVariable: $0.socket] } ?? [:],
                             acp: acpServers(spec.mcpServers, own: mcp, for: "Antigravity"))
    }

    /// The MCP servers as the protocol has them: "visor", the wrapper's, on
    /// stdio, and the spec's HTTP ones by their names. One that needs a
    /// token is left out: the protocol would carry the token itself, and
    /// the agent may keep what it is given.
    static func acpServers(_ servers: [String: String], own: MCP?, for name: String) -> ACP {
        var all: [[String: Any]] = [], leftOut: [String] = []
        if let own {
            all.append(["name": "visor", "command": own.command, "args": ["mcp"],
                        "env": [["name": mcpSocketVariable, "value": own.socket]]])
        }
        for server in servers.keys.sorted() where server != "visor" {
            guard let object = try? JSONSerialization.jsonObject(with: Data((servers[server] ?? "").utf8)) as? [String: Any],
                  let url = object["url"] as? String, !url.isEmpty else { continue }
            guard ["bearerTokenEnvVar", "headersHelper", "headers"].allSatisfy({ object[$0] == nil }) else {
                leftOut.append(server)
                continue
            }
            all.append(["type": "http", "name": server, "url": url, "headers": [Any]()])
        }
        let data = (try? JSONSerialization.data(withJSONObject: all, options: [.sortedKeys, .withoutEscapingSlashes])) ?? Data("[]".utf8)
        return ACP(name: name, servers: String(decoding: data, as: UTF8.self), leftOut: leftOut)
    }

    /// The spec's further MCP servers as Codex takes them (`-c
    /// mcp_servers.<name>.…`), in their names' order: each an HTTP server
    /// (its entry's `url`), with its bearer token read from the variable its
    /// entry names (`bearerTokenEnvVar`, Codex's `bearer_token_env_var`),
    /// so no token is on its command line. "visor" stays the wrapper's own;
    /// a name that isn't a plain TOML key, an entry with no `url`, or a
    /// variable that isn't a plain name is left out. `approved` when the
    /// agent acts (`codexApproves`).
    static func codexServers(_ servers: [String: String], approved: Bool) -> [String] {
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
            if approved { arguments += codexApproves(name) }
        }
        return arguments
    }

    /// The MCP server `name`'s tools run without asking. With the approval
    /// policy "never", Codex in its own sandbox refuses each tool its server
    /// doesn't mark read-only, having nobody to ask. Said only of the
    /// servers the wrapper adds: those in the person's config.toml stay as
    /// they set them.
    private static func codexApproves(_ name: String) -> [String] {
        ["-c", "mcp_servers.\(name).default_tools_approval_mode=\(toml("approve"))"]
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

    /// Whose harness `harness` is, and whether Ori starts it: "claude" (or
    /// none named) and "codex" as they are, "ori-claude" and "ori-codex"
    /// through OpenRouter's Ori, which starts the same program with
    /// OpenRouter as its provider. What the wrapper does for Claude or for
    /// Codex (their lines, their conversations' folders) goes by `family`.
    public static func family(of harness: String) -> (name: String, throughOri: Bool) {
        switch harness {
        case "": ("claude", false)
        case "ori-claude": ("claude", true)
        case "ori-codex": ("codex", true)
        default: (harness, false)
        }
    }

    /// The name of the program of the harness `harness`, as its process has it.
    static func program(of harness: String) -> String {
        let name = family(of: harness).name
        return name == "antigravity" ? "agy" : name
    }

    /// `launch` (Claude's or Codex's) started by Ori instead: `ori claude --
    /// <its arguments>`. Ori finds the program on PATH, so the folder of the
    /// one `launch` found goes first there, and becomes it (no process
    /// between). It sends no telemetry, and neither updates itself nor looks
    /// for an update: which Ori runs is the computer's or the image's to
    /// say. Its key and its address for OpenRouter are the environment's.
    static func throughOri(_ launch: HarnessLaunch, as name: String, program: String? = nil,
                           path: String? = ProcessInfo.processInfo.environment["PATH"]) throws(Problem) -> HarnessLaunch {
        guard let ori = program ?? locate("ori", path: path) else { throw .notFound("ori") }
        var through = launch
        through.executable = ori
        through.arguments = [name, "--"] + launch.arguments
        let folder = URL(fileURLWithPath: launch.executable).deletingLastPathComponent().path
        through.environment["PATH"] = folder + ":" + (path ?? defaultPath)
        through.environment["ORI_TELEMETRY"] = "0"
        through.environment["ORI_DISABLE_UPDATES"] = "1"
        through.environment["ORI_NO_UPDATE_CHECK"] = "1"
        return through
    }

    /// The launch for `spec`'s harness ("claude" when it names none).
    public static func `for`(_ spec: AgentProtocol_V1_AgentSpec, claudeProgram: String? = nil, codexProgram: String? = nil,
                             oriProgram: String? = nil, antigravityProgram: String? = nil, mcp: MCP? = nil) throws(Problem) -> HarnessLaunch {
        let (name, throughOri) = family(of: spec.harness)
        let launch: HarnessLaunch
        switch name {
        case "claude": launch = try claude(spec, program: claudeProgram, mcp: mcp)
        case "codex": launch = try codex(spec, program: codexProgram, mcp: mcp)
        case "antigravity": launch = try antigravity(spec, program: antigravityProgram, mcp: mcp)
        case "echo": launch = .echo
        default: throw .unsupported(spec.harness)
        }
        return throughOri ? try Self.throughOri(launch, as: name, program: oriProgram) : launch
    }

    /// The harness's environment: the wrapper's, without the handover of
    /// the agent's token (AGENT_TOKEN_FD, AGENT_TOKEN_FILE, AGENT_TOKEN),
    /// which is the wrapper's to show, not the harness's to be handed. The
    /// wrapper unsets them too (AgentToken.removeFromEnvironment).
    public static func environment(from wrapper: [String: String]) -> [String: String] {
        wrapper.filter { !TokenHandover.variables.contains($0.key) }
    }

    /// This program's own path, for Claude to start it as its MCP server.
    public static func ownPath() -> String {
        if let linked = try? FileManager.default.destinationOfSymbolicLink(atPath: "/proc/self/exe") { return linked }
        return Bundle.main.executablePath ?? CommandLine.arguments[0]
    }

    /// Where programs are looked for when nothing says.
    private static let defaultPath = "/usr/local/bin:/usr/bin:/bin"

    /// Where `name` is on `path`, if anywhere.
    static func locate(_ name: String, path: String?) -> String? {
        for folder in (path ?? defaultPath).split(separator: ":") {
            let candidate = "\(folder)/\(name)"
            if FileManager.default.isExecutableFile(atPath: candidate) { return candidate }
        }
        return nil
    }
}
